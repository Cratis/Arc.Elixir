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
  `{ctx, Model}`, a qualified `MongoDB.collection(ctx, Model)` or imported `collection(ctx, Model)` call,
  or a variable bound to one of those, or whose document is a `%Model{}` literal, in a function, a `test` or
  `setup` block or top-level script code. A line with
  `# arc:disable ARCCHR0041` is skipped.

  Models are matched by the last segment of their module name. The check does not follow a scope handed to a function
  as an argument, a model chosen at runtime or a connection you open yourself, so it is a guardrail on visible
  calls, not a security boundary.
  """

  @rule "ARCCHR0041"
  @writes [:insert, :insert_many, :save, :update, :update_many, :delete, :delete_many]
  @short_circuit_ops [:&&, :||, :and, :or]
  @kernel_scope_macros [:if, :unless | @short_circuit_ops]
  @mongodb [:Cratis, :Arc, :MongoDB]
  @backing [
    [:Cratis, :Chronicle, :Projections, :Projection],
    [:Cratis, :Chronicle, :Reducers, :Reducer]
  ]
  @read_model [:Cratis, :Chronicle, :ReadModels, :ReadModel]
  @schema [:Cratis, :Chronicle, :Schema]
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
             {:ok, ast} <-
               Code.string_to_quoted(text, file: path, columns: true, token_metadata: true) do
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

          if reads_model?(statements, aliases) and declares_projection?(statements, aliases),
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

  defp declares_projection?(statements, aliases) do
    Enum.any?(statements, fn
      {:def, _, [{:define, _, [_]} | _]} ->
        true

      {:def, _, [{:when, _, [{:define, _, [_]} | _]} | _]} ->
        true

      statement ->
        case schema_call(statement, aliases) do
          {declaration, [_ | _]} when declaration in @type_declarations -> true
          _ -> declares_field_projection?(statement, aliases)
        end
    end)
  end

  defp declares_field_projection?(statement, aliases) do
    {_, found} =
      Macro.prewalk(statement, false, fn node, acc ->
        case schema_call(node, aliases) do
          {:field, [_name, _type, options]} when is_list(options) ->
            {node, acc or Enum.any?(@field_declarations, &Keyword.has_key?(options, &1))}

          _ ->
            {node, acc}
        end
      end)

    found
  end

  defp schema_call({{:., _, [target, name]}, _, args}, aliases) do
    if resolve(target, aliases) == @schema, do: {name, args}
  end

  defp schema_call({name, _, args}, _aliases) when is_atom(name), do: {name, args}
  defp schema_call(_node, _aliases), do: nil

  # -- Writes ---------------------------------------------------------------------------------------

  defp findings(path, text, ast, backed) do
    aliases = aliases(ast)
    names = %{aliases: aliases, imports_mongodb?: imports_mongodb?(ast, aliases)}
    lines = String.split(text, "\n")

    ast
    |> units()
    |> Enum.flat_map(fn body ->
      {_, {_, found}} =
        Macro.traverse(
          unpipe(body),
          {[%{}], []},
          fn node, {[bindings | _] = scopes, found} ->
            # A block inherits the current bindings. Changes are local to this frame.
            scopes = if block_scope?(node), do: [bindings | scopes], else: scopes

            {mark_scopes(node, aliases),
             {scopes, write(node, bindings, names, backed, path, lines) ++ found}}
          end,
          fn node, {[bindings | outer], found} ->
            # The previous binding is still in force while visiting the right-hand side.
            scopes = if block_scope?(node), do: outer, else: [bind(node, bindings, names) | outer]
            {node, {scopes, found}}
          end
        )

      Enum.reverse(found)
    end)
    |> Enum.uniq()
  end

  defp mark_scopes({call, meta, args}, aliases) when is_list(args) do
    args =
      case {control_form(call, aliases), args} do
        {form, args} when form in [:with, :for] ->
          qualifier_scopes(form, args)

        {op, [left, right]} when op in @short_circuit_ops ->
          [left, binding_scope(right)]

        {form, args} when form in [:if, :unless, :case, :cond, :try, :receive] ->
          List.update_at(args, -1, &mark_bodies/1)

        {_, args} ->
          # Only mark block arguments, not ordinary keyword data that happens to use these keys.
          if meta[:do], do: List.update_at(args, -1, &mark_bodies/1), else: args
      end

    {call, meta, args}
  end

  defp mark_scopes(node, _aliases), do: node

  defp control_form({:., _, [Kernel, name]}, _aliases) when name in @kernel_scope_macros, do: name

  defp control_form({:., _, [target, name]}, aliases) when name in @kernel_scope_macros do
    case resolve(target, aliases) do
      [:Kernel] -> name
      [Elixir, :Kernel] -> name
      _ -> nil
    end
  end

  defp control_form(name, _aliases), do: name

  defp qualifier_scopes(form, args) do
    {qualifiers, blocks} = split_block_args(args)
    qualifiers = Enum.map(qualifiers, &mark_generator/1)
    {body, options} = Enum.split_with(blocks, &match?({:do, _}, &1))

    case form do
      # A failed with qualifier runs else from the bindings before the with.
      :with -> [binding_scope(qualifiers ++ body), mark_bodies(options)]
      # Comprehension options are evaluated before the generators and filters, in the same scope.
      :for -> [binding_scope(options ++ qualifiers ++ body)]
    end
  end

  defp split_block_args(args) do
    case Enum.split(args, -1) do
      {qualifiers, [blocks]} when is_list(blocks) ->
        # Keyword options and a do/end block are separate AST arguments.
        case Enum.split(qualifiers, -1) do
          {qualifiers, [options]} when is_list(options) -> {qualifiers, options ++ blocks}
          _ -> {qualifiers, blocks}
        end

      _ ->
        {args, []}
    end
  end

  # A match or generator's input can rebind variables while evaluating it, but not in later qualifiers.
  defp mark_generator({:<-, meta, [left, right]}), do: {:<-, meta, [left, binding_scope(right)]}

  defp mark_generator({:<<>>, meta, segments}) do
    {:<<>>, meta, List.update_at(segments, -1, &mark_generator/1)}
  end

  defp mark_generator(qualifier), do: qualifier

  defp mark_bodies(blocks) when is_list(blocks) do
    Enum.map(blocks, fn
      {key, body} when key in [:do, :else, :rescue, :catch, :after] -> {key, binding_scope(body)}
      other -> other
    end)
  end

  defp mark_bodies(other), do: other

  defp binding_scope(body), do: {:__arc_binding_scope__, [], [body]}

  defp block_scope?({:__arc_binding_scope__, [], [_body]}), do: true
  defp block_scope?({:->, _, _}), do: true
  defp block_scope?(_node), do: false

  defp write({{:., _, [target, name]}, meta, args}, bindings, names, backed, path, lines) do
    if name in @writes and resolve(target, names.aliases) == @mongodb,
      do: judge(name, meta, args, bindings, names, backed, path, lines),
      else: []
  end

  defp write({name, meta, args}, bindings, %{imports_mongodb?: true} = names, backed, path, lines)
       when name in @writes and is_list(args),
       do: judge(name, meta, args, bindings, names, backed, path, lines)

  defp write(_node, _bindings, _names, _backed, _path, _lines), do: []

  defp judge(name, meta, [scope | rest], bindings, names, backed, path, lines) do
    candidates = [
      scope_model(scope, bindings, names) | Enum.map(rest, &struct_model(&1, names.aliases))
    ]

    with model when is_binary(model) <- Enum.find(candidates, &(&1 in backed)),
         line when is_integer(line) <- meta[:line],
         false <- suppressed?(lines, line) do
      [%Finding{path: path, line: line, function: name, model: model}]
    else
      _ -> []
    end
  end

  defp judge(_name, _meta, _args, _bindings, _names, _backed, _path, _lines), do: []

  defp suppressed?(lines, line) do
    case Enum.at(lines, line - 1) do
      text when is_binary(text) -> String.contains?(text, "arc:disable " <> @rule)
      _ -> false
    end
  end

  # {ctx, Model}, a qualified or imported MongoDB.collection call, or a variable bound to either.
  defp scope_model({_ctx, model}, _bindings, names), do: last(model, names.aliases)

  defp scope_model({:{}, _, [_ctx, model | _]}, _bindings, names), do: last(model, names.aliases)

  defp scope_model({{:., _, [target, :collection]}, _, [_ctx, model | _]}, _bindings, names) do
    if resolve(target, names.aliases) == @mongodb, do: last(model, names.aliases)
  end

  defp scope_model(
         {:collection, _, [_ctx, model | _]},
         _bindings,
         %{imports_mongodb?: true} = names
       ),
       do: last(model, names.aliases)

  defp scope_model({name, _, context}, bindings, _names)
       when is_atom(name) and is_atom(context),
       do: Map.get(bindings, name)

  defp scope_model(_scope, _bindings, _names), do: nil

  defp struct_model({:%, _, [model, _fields]}, aliases), do: last(model, aliases)
  defp struct_model(_other, _aliases), do: nil

  defp bind({:=, _, [{name, _, context}, value]}, bindings, names)
       when is_atom(name) and is_atom(context) do
    case scope_model(value, bindings, names) do
      nil -> Map.delete(bindings, name)
      model -> Map.put(bindings, name, model)
    end
  end

  defp bind(_node, bindings, _names), do: bindings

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
