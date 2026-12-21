# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.MongoDB.ReadModelWrites do
  @moduledoc """
  ARCCHR0041: finds application code that writes a Chronicle-backed read model through its MongoDB collection.

  A read model that a Chronicle projection or reducer builds changes by appending events. A write through its
  collection bypasses the events that explain the state and is replaced the next time the model is replayed.

  Run it with `mix arc.read_model_writes`, for example in CI. The check reads the source without compiling it.

  A module is a Chronicle-backed read model when a `use Cratis.Chronicle.Projections.Projection, model: Model` or
  `use Cratis.Chronicle.Reducers.Reducer, model: Model` in any checked file names it, or when it is a model-bound
  read model: it uses `Cratis.Chronicle.ReadModels.ReadModel` and declares how events project into it, with
  `define/1`, a type-level declaration such as `from_event` or `removed_with_event`, or a field option such as
  `set_from:`, `count:` or `children_from:`. A write is a call of `insert`,
  `insert_many`, `save`, `update`, `update_many`, `delete` or `delete_many` of `Cratis.Arc.MongoDB` whose scope is
  `{ctx, Model}`, `MongoDB.collection(ctx, Model)` or a variable bound to either, or whose document is a
  `%Model{}` literal, in a function, a `test` or `setup` block or top-level script code. A line with
  `# arc:disable ARCCHR0041` is skipped.

  Models are matched by the last segment of their module name. The check does not follow a scope handed to a function
  as an argument, a model chosen at runtime or a connection you open yourself, so it is a guardrail on visible
  calls, not a security boundary.
  """

  @rule "ARCCHR0041"
  @writes [:insert, :insert_many, :save, :update, :update_many, :delete, :delete_many]
  @mongodb [:Cratis, :Arc, :MongoDB]
  @backing [
    [:Cratis, :Chronicle, :Projections, :Projection],
    [:Cratis, :Chronicle, :Reducers, :Reducer]
  ]
  @read_model [:Cratis, :Chronicle, :ReadModels, :ReadModel]
  @type_declarations [
    :from_event,
    :removed_with_event,
    :removed_with_join_event,
    :enters_on_event,
    :variant_of_identity
  ]
  @field_declarations [
    :set_from,
    :set_value,
    :set_from_context,
    :set_from_event_source_id,
    :add_from,
    :subtract_from,
    :increment,
    :decrement,
    :count,
    :clear_with,
    :from_every,
    :join,
    :children_from
  ]

  defmodule Finding do
    @moduledoc "One write to a Chronicle-backed read model."
    @enforce_keys [:path, :line, :function, :model]
    defstruct [:path, :line, :function, :model]

    @type t :: %__MODULE__{
            path: Path.t(),
            line: pos_integer(),
            function: atom(),
            model: String.t()
          }
  end

  @doc "The rule identifier."
  @spec rule() :: String.t()
  def rule, do: @rule

  @doc """
  Checks the Elixir files under the paths. Backing is collected across all of them before any write is judged.
  """
  @spec check([Path.t()]) :: [Finding.t()]
  def check(paths) do
    sources =
      paths
      |> Enum.flat_map(&files/1)
      |> Enum.flat_map(fn path ->
        with {:ok, text} <- File.read(path),
             {:ok, ast} <- Code.string_to_quoted(text, file: path, columns: true) do
          [{path, text, ast}]
        else
          _ -> []
        end
      end)

    backed = sources |> Enum.flat_map(fn {_, _, ast} -> backed_models(ast) end) |> MapSet.new()

    sources
    |> Enum.flat_map(fn {path, text, ast} -> findings(path, text, ast, backed) end)
    |> Enum.sort_by(&{&1.path, &1.line})
  end

  @doc "A finding as one line of output."
  @spec format(Finding.t()) :: String.t()
  def format(%Finding{} = finding) do
    "#{finding.path}:#{finding.line}: #{@rule} #{finding.function} writes to read model #{finding.model}, " <>
      "which only its Chronicle projection or reducer may change. Append an event instead."
  end

  defp files(path) do
    cond do
      File.dir?(path) -> Path.wildcard(Path.join(path, "**/*.{ex,exs}"))
      File.regular?(path) -> [path]
      true -> []
    end
  end

  # -- Backing --------------------------------------------------------------------------------------

  defp backed_models(ast) do
    aliases = aliases(ast)

    {_, models} =
      Macro.prewalk(ast, [], fn
        {:use, _, [target, options]} = node, found when is_list(options) ->
          with true <- resolve(target, aliases) in @backing,
               {:ok, model} <- Keyword.fetch(options, :model),
               name when is_binary(name) <- last(model, aliases) do
            {node, [name | found]}
          else
            _ -> {node, found}
          end

        node, found ->
          {node, found}
      end)

    models ++ model_bound(ast, aliases)
  end

  # A read model module that declares its own projection.
  defp model_bound(ast, aliases) do
    {_, models} =
      Macro.prewalk(ast, [], fn
        {:defmodule, _, [{:__aliases__, _, parts}, [do: body]]} = node, found ->
          statements = statements(body)

          if reads_model?(statements, aliases) and declares_projection?(statements),
            do: {node, [parts |> List.last() |> Atom.to_string() | found]},
            else: {node, found}

        node, found ->
          {node, found}
      end)

    models
  end

  defp statements({:__block__, _, statements}), do: statements
  defp statements(statement), do: [statement]

  defp reads_model?(statements, aliases) do
    Enum.any?(statements, fn
      {:use, _, [target | _]} -> resolve(target, aliases) == @read_model
      _ -> false
    end)
  end

  defp declares_projection?(statements) do
    Enum.any?(statements, fn
      {declaration, _, [_ | _]} when declaration in @type_declarations -> true
      {:def, _, [{:define, _, [_]} | _]} -> true
      {:def, _, [{:when, _, [{:define, _, [_]} | _]} | _]} -> true
      statement -> declares_field_projection?(statement)
    end)
  end

  defp declares_field_projection?(statement) do
    {_, found} =
      Macro.prewalk(statement, false, fn
        {:field, _, [_name, _type, options]} = node, acc when is_list(options) ->
          {node, acc or Enum.any?(@field_declarations, &Keyword.has_key?(options, &1))}

        node, acc ->
          {node, acc}
      end)

    found
  end

  # -- Writes ---------------------------------------------------------------------------------------

  defp findings(path, text, ast, backed) do
    aliases = aliases(ast)
    imports_mongodb? = imports_mongodb?(ast, aliases)
    lines = String.split(text, "\n")

    ast
    |> units()
    |> Enum.flat_map(fn body ->
      body = unpipe(body)
      bindings = bindings(body, aliases)

      {_, found} =
        Macro.prewalk(body, [], fn node, acc ->
          {node, acc ++ write(node, bindings, aliases, imports_mongodb?, backed, path, lines)}
        end)

      found
    end)
    |> Enum.uniq()
  end

  defp write(
         {{:., _, [target, name]}, meta, args},
         bindings,
         aliases,
         _imports?,
         backed,
         path,
         lines
       ) do
    if name in @writes and resolve(target, aliases) == @mongodb,
      do: judge(name, meta, args, bindings, aliases, backed, path, lines),
      else: []
  end

  defp write({name, meta, args}, bindings, aliases, imports?, backed, path, lines)
       when is_atom(name) do
    if imports? and name in @writes and is_list(args),
      do: judge(name, meta, args, bindings, aliases, backed, path, lines),
      else: []
  end

  defp write(_node, _bindings, _aliases, _imports?, _backed, _path, _lines), do: []

  defp judge(name, meta, [scope | rest], bindings, aliases, backed, path, lines) do
    candidates = [
      scope_model(scope, bindings, aliases) | Enum.map(rest, &struct_model(&1, aliases))
    ]

    with model when is_binary(model) <- Enum.find(candidates, &(&1 in backed)),
         line when is_integer(line) <- meta[:line],
         false <- suppressed?(lines, line) do
      [%Finding{path: path, line: line, function: name, model: model}]
    else
      _ -> []
    end
  end

  defp judge(_name, _meta, _args, _bindings, _aliases, _backed, _path, _lines), do: []

  defp suppressed?(lines, line) do
    case Enum.at(lines, line - 1) do
      text when is_binary(text) -> String.contains?(text, "arc:disable " <> @rule)
      _ -> false
    end
  end

  # {ctx, Model}, MongoDB.collection(ctx, Model) or a variable bound to either.
  defp scope_model({_ctx, model}, _bindings, aliases), do: last(model, aliases)

  defp scope_model({:{}, _, [_ctx, model | _]}, _bindings, aliases), do: last(model, aliases)

  defp scope_model({{:., _, [target, :collection]}, _, [_ctx, model | _]}, _bindings, aliases) do
    if resolve(target, aliases) == @mongodb, do: last(model, aliases)
  end

  defp scope_model({name, _, context}, bindings, _aliases)
       when is_atom(name) and is_atom(context),
       do: Map.get(bindings, name)

  defp scope_model(_scope, _bindings, _aliases), do: nil

  defp struct_model({:%, _, [model, _fields]}, aliases), do: last(model, aliases)
  defp struct_model(_other, _aliases), do: nil

  defp bindings(body, aliases) do
    {_, found} =
      Macro.prewalk(body, %{}, fn
        {:=, _, [{name, _, context}, value]} = node, acc
        when is_atom(name) and is_atom(context) ->
          case scope_model(value, acc, aliases) do
            nil -> {node, acc}
            model -> {node, Map.put(acc, name, model)}
          end

        node, acc ->
          {node, acc}
      end)

    found
  end

  # Each function, `test` and `setup` block is a unit of its own, so a binding stays in it; the rest of the file,
  # top-level script code included, is one more.
  defp units(ast) do
    {rest, bodies} =
      Macro.prewalk(ast, [], fn
        {kind, _, [_head, body]}, acc when kind in [:def, :defp, :defmacro, :defmacrop] ->
          {nil, [body | acc]}

        {kind, _, [_ | _] = args} = node, acc when kind in [:test, :setup, :setup_all] ->
          case List.last(args) do
            [do: body] -> {nil, [body | acc]}
            _ -> {node, acc}
          end

        node, acc ->
          {node, acc}
      end)

    Enum.reverse(bodies) ++ [rest]
  end

  # a |> f(b) becomes f(a, b), so a piped scope is seen as the first argument.
  defp unpipe(ast) do
    Macro.prewalk(ast, fn
      {:|>, _, [left, {{:., _, _} = remote, meta, args}]} ->
        {remote, meta, [left | args]}

      {:|>, _, [left, {name, meta, args}]} when is_atom(name) and is_list(args) ->
        {name, meta, [left | args]}

      node ->
        node
    end)
  end

  # -- Names ----------------------------------------------------------------------------------------

  defp aliases(ast) do
    {_, found} =
      Macro.prewalk(ast, %{}, fn
        {:alias, _, [{:__aliases__, _, parts}]} = node, acc ->
          {node, Map.put(acc, List.last(parts), parts)}

        {:alias, _, [{:__aliases__, _, parts}, options]} = node, acc when is_list(options) ->
          case Keyword.get(options, :as) do
            {:__aliases__, _, [name]} -> {node, Map.put(acc, name, parts)}
            _ -> {node, acc}
          end

        {:alias, _, [{{:., _, [{:__aliases__, _, base}, :{}]}, _, children}]} = node, acc ->
          {node,
           Enum.reduce(children, acc, fn {:__aliases__, _, rest}, map ->
             Map.put(map, List.last(rest), base ++ rest)
           end)}

        node, acc ->
          {node, acc}
      end)

    found
  end

  defp imports_mongodb?(ast, aliases) do
    {_, found} =
      Macro.prewalk(ast, false, fn
        {kind, _, [target | _]} = node, acc when kind in [:import, :use] ->
          {node, acc or resolve(target, aliases) == @mongodb}

        node, acc ->
          {node, acc}
      end)

    found
  end

  defp resolve({:__aliases__, _, [head | tail] = parts}, aliases) do
    case Map.fetch(aliases, head) do
      {:ok, full} -> full ++ tail
      :error -> parts
    end
  end

  defp resolve(_other, _aliases), do: nil

  defp last({:__aliases__, _, _} = alias_ast, aliases),
    do: alias_ast |> resolve(aliases) |> List.last() |> Atom.to_string()

  defp last({:__MODULE__, _, _}, _aliases), do: nil
  defp last(_other, _aliases), do: nil
end
