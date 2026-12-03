# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.Localization.AcceptLanguage do
  @moduledoc false

  alias Cratis.Arc.Localization.{Policy, Tag}

  @max_header_bytes 8_192
  @max_entries 32
  @quality ~r/\A[qQ]=(0|1)(?:\.([0-9]{0,3}))?\z/

  def select(policy, headers) do
    entries = preferences(policy, headers)
    eligible? = &eligible?(entries, &1)
    first = Policy.first_eligible(policy, eligible?)

    selected =
      entries
      |> Enum.take_while(&(&1.weight > 0))
      |> Enum.find_value(fn
        %{tag: "*"} -> first
        %{tag: tag} -> Policy.match_base(policy, tag, eligible?)
      end)

    {selected, first || policy.default}
  end

  def quality(parameter) do
    case Regex.run(@quality, parameter, capture: :all_but_first) do
      ["0", fraction] -> fraction |> String.pad_trailing(3, "0") |> String.to_integer()
      ["0"] -> 0
      ["1"] -> 1000
      ["1", fraction] -> if String.trim(fraction, "0") == "", do: 1000
      nil -> nil
    end
  end

  # Only HTTP optional whitespace (SP / HTAB) is permitted here.
  def trim_ows(value), do: Regex.replace(~r/\A[ \t]+|[ \t]+\z/, value, "")

  defp preferences(policy, headers) do
    size = Enum.reduce(headers, -1, &(byte_size(&1) + 1 + &2))

    if size > @max_header_bytes do
      []
    else
      headers
      |> Enum.join(",")
      |> String.split(",", parts: @max_entries + 1)
      |> Enum.take(@max_entries)
      |> Enum.with_index()
      |> Enum.reduce(%{}, fn {entry, index}, result -> add(result, policy, entry, index) end)
      |> Map.values()
      |> Enum.sort_by(&{-&1.weight, &1.index})
    end
  end

  defp add(result, policy, entry, index) do
    {candidate, weight} =
      case :binary.split(entry, ";") do
        [tag] -> {trim_ows(tag), 1000}
        [tag, parameter] -> {trim_ows(tag), quality(trim_ows(parameter))}
      end

    tag = if candidate == "*", do: candidate, else: Tag.base(candidate)
    put_preference(result, policy, tag, weight, index)
  end

  defp put_preference(result, _policy, nil, _weight, _index), do: result
  defp put_preference(result, _policy, _tag, nil, _index), do: result

  defp put_preference(result, policy, tag, weight, index) do
    case result[tag] do
      %{weight: previous} when previous >= weight ->
        result

      _ ->
        Map.put(result, tag, %{
          tag: tag,
          alias: Policy.resolve(policy, tag),
          weight: weight,
          index: index
        })
    end
  end

  defp eligible?(entries, tag) do
    {positive, excluded} =
      Enum.reduce(entries, {-1, -1}, fn entry, {positive, excluded} ->
        rank = max(2 * prefix_length(entry.tag, tag) + 1, 2 * prefix_length(entry.alias, tag))

        if entry.weight == 0,
          do: {positive, max(excluded, rank)},
          else: {max(positive, rank), excluded}
      end)

    excluded < 0 or positive > excluded
  end

  defp prefix_length("*", _tag), do: 0

  defp prefix_length(prefix, tag) do
    if prefix == tag or String.starts_with?(tag, prefix <> "-"), do: byte_size(prefix), else: -1
  end
end
