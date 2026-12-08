# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.Availability.Tree do
  @moduledoc """
  The availability tree: the structure of an application as clients navigate it for what is available.

  Modules, features, sub-features and slices are nested objects; each command and query is the full name the
  server reports it by when it is not available. A client derives what is available at every level from the parts
  the server lists, so it needs this structure to know which parts sit below which level.

      mix arc.gen.proxies --availability-tree assets/src/arc/availability.ts

  or `arc: [availability_tree: "assets/src/arc/availability.ts"]` in `mix.exs`. It is optional.

  `isAvailable` and `reason` are members of every node on the client, so a level or part cannot be named like that.
  """

  alias Cratis.Arc.ProxyGenerator

  @reserved ["isAvailable", "reason"]
  @doc_comment """
  /**
   * The structure of the application for availability: modules, features, sub-features and slices, with the
   * commands and queries as the full names the server knows them by.
   * Pass it to `useAvailability` to navigate what is available.
   */
  """

  @doc "The TypeScript module of the tree of `application`, or the names that cannot be part of it."
  @spec render(module()) :: {:ok, String.t()} | {:error, [String.t()]}
  def render(application) do
    state = Cratis.Arc.Application.state(application)

    parts =
      Cratis.Arc.Availability.build(state.config, state.commands, state.read_models).list

    {tree, errors} =
      Enum.reduce(parts, {%{}, []}, fn part, {tree, errors} ->
        case add(tree, segments(part), part.name) do
          {:ok, tree} -> {tree, errors}
          {:error, message} -> {tree, errors ++ [message]}
        end
      end)

    if errors == [],
      do:
        {:ok, @doc_comment <> "export const availability = " <> object(tree, 0) <> " as const;\n"},
      else: {:error, errors}
  end

  @doc """
  Writes the tree to `path`, leaving an unchanged file alone. Returns `{:ok, :written | :unchanged}` (or
  `:stale` with `dry_run: true` when it would change).
  """
  @spec write(module(), Path.t(), keyword()) ::
          {:ok, :written | :unchanged | :stale} | {:error, [String.t()]}
  def write(application, path, opts \\ []) do
    with {:ok, body} <- render(application) do
      content = ProxyGenerator.marked("availability", body)

      cond do
        File.exists?(path) and File.read!(path) == content ->
          {:ok, :unchanged}

        Keyword.get(opts, :dry_run, false) ->
          {:ok, :stale}

        true ->
          File.mkdir_p!(Path.dirname(path))
          File.write!(path, content)
          {:ok, :written}
      end
    end
  end

  defp segments(%{module: module, feature: feature, slice: slice, name: name}) do
    leaf = name |> String.split(".") |> List.last()
    Enum.reject([module | String.split(feature, ".")] ++ [slice], &(&1 in [nil, ""])) ++ [leaf]
  end

  @doc false
  def __add__(tree, segments, name) do
    case add(tree, segments, name, []) do
      {:ok, tree} -> {:ok, tree}
      {:error, message} -> {:error, [message]}
    end
  end

  defp add(tree, segments, name), do: add(tree, segments, name, [])

  defp add(_tree, [segment | _], name, path) when segment in @reserved do
    where = Enum.join(Enum.reverse([segment | path]), ".")

    {:error,
     "'#{where}' (for #{name}) cannot be part of the availability tree: '#{segment}' is a member of every node. Rename it."}
  end

  defp add(tree, [leaf], name, path) do
    if Map.has_key?(tree, leaf) do
      {:error,
       "'#{Enum.join(Enum.reverse([leaf | path]), ".")}' is both a part (#{name}) and the name of a module, feature or slice. Rename one."}
    else
      {:ok, Map.put(tree, leaf, name)}
    end
  end

  defp add(tree, [segment | rest], name, path) do
    case Map.get(tree, segment, %{}) do
      child when is_map(child) ->
        with {:ok, child} <- add(child, rest, name, [segment | path]),
             do: {:ok, Map.put(tree, segment, child)}

      existing ->
        {:error,
         "'#{Enum.join(Enum.reverse([segment | path]), ".")}' is both a part (#{existing}) and the name of a module, feature or slice. Rename one."}
    end
  end

  defp object(tree, _depth) when map_size(tree) == 0, do: "{}"

  defp object(tree, depth) do
    indent = String.duplicate(" ", (depth + 1) * 4)

    entries =
      tree
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map_join(",\n", fn
        {name, child} when is_map(child) ->
          indent <> key(name) <> ": " <> object(child, depth + 1)

        {name, part} ->
          indent <> key(name) <> ": " <> quote_string(part)
      end)

    "{\n" <> entries <> "\n" <> String.duplicate(" ", depth * 4) <> "}"
  end

  defp key(name),
    do: if(name =~ ~r/^[A-Za-z_$][A-Za-z0-9_$]*$/, do: name, else: quote_string(name))

  defp quote_string(value),
    do: "'" <> (value |> String.replace("\\", "\\\\") |> String.replace("'", "\\'")) <> "'"
end
