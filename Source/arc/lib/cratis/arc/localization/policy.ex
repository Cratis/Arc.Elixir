# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.Localization.Policy do
  @moduledoc false

  alias Cratis.Arc.Localization.Tag

  defstruct [:default, :ordered, :spelling, :aliases, :providers]

  @providers [:accept_language, :query_string, :cookie]

  def build!(nil), do: nil

  def build!(opts) do
    languages = Keyword.fetch!(opts, :languages)
    default = Keyword.fetch!(opts, :default)
    providers = Keyword.get(opts, :providers, [:accept_language])
    aliases = Keyword.get(opts, :aliases, %{})

    ordered = Enum.map(languages, &base_key!/1)

    if ordered == [] or Enum.uniq(ordered) != ordered do
      raise ArgumentError, "UI languages must be nonempty and distinct"
    end

    default_key = base_key!(default)

    unless default_key in ordered do
      raise ArgumentError, "default UI language must be supported"
    end

    unless is_list(providers) and providers != [] and Enum.uniq(providers) == providers and
             Enum.all?(providers, &(&1 in @providers)) do
      raise ArgumentError, "localization providers must be nonempty, known and distinct"
    end

    spelling = Map.new(languages, &{base_key!(&1), Tag.canonical_base(&1)})

    %__MODULE__{
      default: Map.fetch!(spelling, default_key),
      ordered: ordered,
      spelling: spelling,
      providers: providers,
      aliases: aliases!(aliases)
    }
  end

  defp base_key!(tag) do
    case Tag.canonical_base(tag) do
      nil -> raise ArgumentError, "expected a BCP 47 UI base tag, got: #{inspect(tag)}"
      canonical -> String.downcase(canonical, :ascii)
    end
  end

  defp aliases!(entries) when is_map(entries) do
    aliases = Map.new(entries, fn {from, to} -> {base_key!(from), base_key!(to)} end)

    if map_size(aliases) != map_size(entries) do
      raise ArgumentError, "localization aliases must have distinct source tags"
    end

    # Check language-only cycles before full rewrites: otherwise a rewrite
    # could retain and grow its suffix indefinitely without repeating a tag.
    Enum.each(Map.keys(aliases), fn key ->
      check_cycle!(key, &primary(aliases[&1]), MapSet.new())
    end)

    Enum.each(Map.keys(aliases), fn key ->
      check_cycle!(key, &rewrite(aliases, &1), MapSet.new())
    end)

    aliases
  end

  defp aliases!(_), do: raise(ArgumentError, "localization aliases must be a map")

  defp check_cycle!(nil, _next, _seen), do: :ok

  defp check_cycle!(key, next, seen) do
    if MapSet.member?(seen, key),
      do: raise(ArgumentError, "localization aliases must be cycle-free")

    check_cycle!(next.(key), next, MapSet.put(seen, key))
  end

  defp primary(nil), do: nil
  defp primary(tag), do: tag |> :binary.split("-") |> hd()

  defp rewrite(aliases, tag) do
    aliases[tag] ||
      case :binary.split(tag, "-") do
        [language, suffix] -> if target = aliases[language], do: target <> "-" <> suffix
        [_] -> nil
      end
  end

  def resolve(%__MODULE__{aliases: aliases} = policy, base) do
    case rewrite(aliases, base) do
      nil -> base
      next -> resolve(policy, next)
    end
  end

  def match(policy, tag, eligible? \\ fn _ -> true end),
    do: match_base(policy, Tag.base(tag), eligible?)

  def match_base(_policy, nil, _eligible?), do: nil

  def match_base(policy, base, eligible?) do
    aliased = resolve(policy, base)

    exact(policy, base, eligible?) || lookup(policy, aliased, eligible?) ||
      descendant(policy, aliased, eligible?)
  end

  defp exact(policy, key, eligible?) do
    if spelling = policy.spelling[key], do: if(eligible?.(key), do: spelling)
  end

  defp lookup(policy, tag, eligible?) do
    exact(policy, tag, eligible?) ||
      case :binary.matches(tag, "-") do
        [] ->
          nil

        matches ->
          {index, _} = List.last(matches)
          lookup(policy, binary_part(tag, 0, index), eligible?)
      end
  end

  defp descendant(policy, base, eligible?) do
    case Enum.filter(policy.ordered, &(String.starts_with?(&1, base <> "-") and eligible?.(&1))) do
      [unique] -> policy.spelling[unique]
      _ -> nil
    end
  end

  def first_eligible(policy, eligible?) do
    default = String.downcase(policy.default, :ascii)
    key = if eligible?.(default), do: default, else: Enum.find(policy.ordered, eligible?)
    policy.spelling[key]
  end
end
