# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.Localization.Catalog do
  @moduledoc false

  alias Cratis.Arc.Localization.{Policy, Tag}

  def build!(catalogs) when is_list(catalogs), do: Enum.reduce(catalogs, %{}, &register!/2)
  def build!(_), do: raise(ArgumentError, "message catalogs must be a list of maps")

  defp register!(catalog, registered) when is_map(catalog) do
    Enum.reduce(catalog, registered, fn {tag, entries}, result ->
      canonical = Tag.canonical_base(tag)

      unless canonical && is_map(entries) do
        raise ArgumentError, "catalog entries must be maps keyed by BCP 47 UI base tags"
      end

      key = String.downcase(canonical, :ascii)
      Map.put(result, key, merge!(Map.get(result, key, %{}), entries))
    end)
  end

  defp register!(_, _), do: raise(ArgumentError, "message catalogs must be maps")

  defp merge!(before, entries) do
    Enum.reduce(entries, before, fn {id, text}, result ->
      validate_message!(id, text)

      if Map.has_key?(result, id) do
        raise ArgumentError, "duplicate catalog message ID #{inspect(id)}"
      end

      Map.put(result, id, text)
    end)
  end

  defp validate_message!(id, text) when is_binary(id) and id != "" and is_binary(text), do: :ok

  defp validate_message!(_, _),
    do: raise(ArgumentError, "catalog messages need nonempty IDs and string text")

  def lookup(catalog, nil, tag, id), do: fetch(catalog, key(tag), id)

  def lookup(catalog, policy, tag, id) do
    selected = Policy.match(policy, tag, &Map.has_key?(Map.get(catalog, &1, %{}), id))
    fetch(catalog, key(selected || policy.default), id)
  end

  defp key(nil), do: nil
  defp key(tag), do: String.downcase(tag, :ascii)

  defp fetch(catalog, key, id), do: Map.fetch(Map.get(catalog, key, %{}), id)
end
