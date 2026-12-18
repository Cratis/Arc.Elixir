# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.Upgrade.V2 do
  @moduledoc """
  Rewrites Elixir source written against Arc 1.x to the 2.0 declarations.

  Used by `mix arc.upgrade`. It edits only the code it changes, so comments and layout elsewhere
  are kept:

    * `@query opts` / `@observe opts` before a `def name(args, ctx)` becomes
      `query :name, opts do ... end` / `observe :name, opts do ... end`. Arguments bound by
      another pattern than the declared parameters' names, or a context named other than `ctx`,
      are matched at the start of the block. Guarded and multi-clause queries are left for
      manual migration.
    * The `types:` option of `use Cratis.Arc.ReadModel` is removed: the proxy reads field types
      from the model's Chronicle `schema`.

  `rewrite/1` returns the new source and the notices for anything it left for a person.
  """

  @read_model [:Cratis, :Arc, :ReadModel]

  @spec rewrite(String.t()) :: {String.t(), [String.t()]}
  def rewrite(source) do
    case Sourceror.parse_string(source) do
      {:ok, ast} ->
        {patches, notices} =
          ast
          |> modules()
          |> Enum.map(&module_patches(&1, source))
          |> Enum.reduce({[], []}, fn {p, n}, {ps, ns} -> {ps ++ p, ns ++ n} end)

        {Sourceror.patch_string(source, patches), notices}

      {:error, _} ->
        {source, []}
    end
  end

  defp modules(ast) do
    {_, found} =
      Macro.prewalk(ast, [], fn
        {:defmodule, _, [{:__aliases__, _, parts}, [{_do, body}]]} = node, acc ->
          {node, [{parts, statements(body)} | acc]}

        node, acc ->
          {node, acc}
      end)

    Enum.reverse(found)
  end

  defp statements({:__block__, _, stmts}) when is_list(stmts), do: stmts
  defp statements(stmt), do: [stmt]

  defp module_patches({parts, stmts}, source) do
    case Enum.find(stmts, &match?({:use, _, [{:__aliases__, _, @read_model} | _]}, &1)) do
      nil ->
        {[], []}

      use_node ->
        manual = multi_clause_queries(stmts)
        {patches, guarded} = query_patches(stmts, source, manual)

        {types_patch(use_node) ++ patches,
         notices(parts, manual, guarded) ++ types_notice(use_node, parts, source)}
    end
  end

  # A query whose function has more than one clause is left for a person.
  defp multi_clause_queries(stmts) do
    stmts
    |> Enum.flat_map(fn
      {:def, _, [head | _]} -> [name_of(head)]
      _ -> []
    end)
    |> Enum.frequencies()
    |> Enum.filter(fn {name, count} -> count > 1 and query_name?(stmts, name) end)
    |> Enum.map(&elem(&1, 0))
  end

  defp notices(parts, multi_clause, guarded) do
    module = inspect(Module.concat(parts))

    Enum.map(multi_clause, fn name ->
      "#{module}.#{name}: a query with more than one clause; merge them into one query block"
    end) ++
      Enum.map(guarded, fn name ->
        "#{module}.#{name}: a query with a guard; preserve it when migrating to a query block"
      end)
  end

  defp query_name?(stmts, name) do
    stmts
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.any?(fn
      [{:@, _, [{attr, _, _}]}, {:def, _, [head | _]}] when attr in [:query, :observe] ->
        name_of(head) == name

      _ ->
        false
    end)
  end

  defp types_patch({:use, meta, [alias, opts]} = node) when is_list(opts) do
    case Enum.reject(opts, fn {key, _} -> key_name(key) == :types end) do
      ^opts ->
        []

      kept ->
        meta = Keyword.drop(meta, [:leading_comments, :trailing_comments])
        text = Sourceror.to_string({:use, meta, [alias, kept]})
        [%{range: Sourceror.get_range(node), change: text}]
    end
  end

  defp types_patch(_node), do: []

  # The proxy now reads field types from the model's schema, so the hints move there.
  defp types_notice({:use, _, [_alias, opts]}, parts, source) when is_list(opts) do
    case Enum.find(opts, fn {key, _} -> key_name(key) == :types end) do
      nil ->
        []

      {_, types} ->
        [
          "#{inspect(Module.concat(parts))}: removed types: #{slice(source, types)}; give those " <>
            "fields these types in the model's schema"
        ]
    end
  end

  defp types_notice(_node, _parts, _source), do: []

  defp key_name({:__block__, _, [key]}), do: key
  defp key_name(key), do: key

  # Each rewritable @query/@observe attribute is removed and its def becomes the block.
  defp query_patches(stmts, source, manual) do
    {patches, guarded} =
      stmts
      |> Enum.with_index()
      |> Enum.map_reduce([], fn
        {{:@, _, [{attr, _, [opts]}]} = node, index}, guarded when attr in [:query, :observe] ->
          case Enum.find(Enum.drop(stmts, index + 1), &match?({:def, _, _}, &1)) do
            {:def, _, [head | _]} = definition ->
              name = name_of(head)

              cond do
                name in manual -> {[], guarded}
                match?({:when, _, _}, head) -> {[], [name | guarded]}
                true -> {[remove_lines(node), block(attr, opts, definition, source)], guarded}
              end

            nil ->
              {[], guarded}
          end

        _, guarded ->
          {[], guarded}
      end)

    {List.flatten(patches), guarded |> Enum.reverse() |> Enum.uniq()}
  end

  defp block(macro, opts, {:def, _, [head, [{_do, body}]]} = definition, source) do
    {name, args} = head_parts(head)
    [args_pattern, ctx_pattern] = args

    prelude =
      Enum.reject(
        [
          args_prelude(args_pattern, opts, source),
          ctx_prelude(ctx_pattern, source)
        ],
        &is_nil/1
      )

    opts_text = options_text(opts, source)

    header =
      if opts_text == "", do: "#{macro} :#{name} do", else: "#{macro} :#{name}, #{opts_text} do"

    lines = prelude ++ [slice(source, body)]

    text = header <> "\n" <> Enum.map_join(lines, "\n", &indent(&1, 2)) <> "\nend"

    %{range: Sourceror.get_range(definition), change: text}
  end

  defp head_parts({name, _, args}), do: {name, args}

  defp name_of({:when, _, [call, _]}), do: name_of(call)
  defp name_of({name, _, _}), do: name

  @ignored ["_", "_args", "_a", "args"]

  defp args_prelude({name, _, context} = pattern, _opts, source)
       when is_atom(name) and is_atom(context) do
    if Atom.to_string(name) in @ignored, do: nil, else: "#{slice(source, pattern)} = args"
  end

  defp args_prelude({:%{}, _, pairs} = pattern, _opts, source) do
    same_names? =
      Enum.all?(pairs, fn
        {key, {var, _, context}} when is_atom(var) and is_atom(context) -> key_name(key) == var
        _ -> false
      end)

    if same_names?, do: nil, else: "#{slice(source, pattern)} = args"
  end

  defp args_prelude(pattern, _opts, source), do: "#{slice(source, pattern)} = args"

  defp ctx_prelude({name, _, context} = pattern, source)
       when is_atom(name) and is_atom(context) do
    if String.starts_with?(Atom.to_string(name), "_") or name == :ctx,
      do: nil,
      else: "#{slice(source, pattern)} = ctx"
  end

  defp ctx_prelude(pattern, source), do: "#{slice(source, pattern)} = ctx"

  defp options_text([], _source), do: ""

  defp options_text([{key, _} | _] = keywords, source) when is_tuple(key) do
    {_, last} = List.last(keywords)
    slice_range(source, Sourceror.get_range(key).start, Sourceror.get_range(last).end)
  end

  defp options_text(node, source), do: slice(source, node)

  defp indent(text, by) do
    text
    |> String.split("\n")
    |> Enum.map_join("\n", fn
      "" -> ""
      line -> String.duplicate(" ", by) <> line
    end)
  end

  defp slice(source, node) do
    range = Sourceror.get_range(node)
    slice_range(source, range.start, range.end)
  end

  defp slice_range(source, start, stop) do
    lines = String.split(source, "\n")

    lines
    |> Enum.slice((start[:line] - 1)..(stop[:line] - 1))
    |> then(fn
      [single] ->
        String.slice(single, (start[:column] - 1)..(stop[:column] - 2)//1)

      [first | rest] ->
        {middle, [last]} = Enum.split(rest, -1)

        Enum.join(
          [String.slice(first, (start[:column] - 1)..-1//1)] ++
            middle ++ [String.slice(last, 0..(stop[:column] - 2)//1)],
          "\n"
        )
    end)
  end

  defp remove_lines(node) do
    range = Sourceror.get_range(node)

    %{
      range: %{
        start: [line: range.start[:line], column: 1],
        end: [line: range.end[:line] + 1, column: 1]
      },
      change: ""
    }
  end
end
