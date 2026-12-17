# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.MongoDB.Pluralizer do
  @moduledoc """
  Pluralizes the English name of a document module, so a collection is named the way the .NET package
  names it (`Book` is stored in `Books`, `Family` in `Families`, `Person` in `People`).

  It follows the rules Humanizer's `Pluralize()` applies, which Arc on .NET uses for read model
  collections: uncountable words stay as they are, irregular words are looked up, and otherwise the
  last matching rule wins. The word is the end of the name, so `ShipStatus` becomes `ShipStatuses`.
  Anything else is named by a `Cratis.Arc.MongoDB.NamingPolicy` of your own, or `collection:` on the
  document.
  """

  @uncountable ~w(equipment information rice money species series fish sheep deer jeans police data feedback metadata)

  @irregular %{
    "person" => "people",
    "man" => "men",
    "woman" => "women",
    "child" => "children",
    "sex" => "sexes",
    "move" => "moves",
    "goose" => "geese",
    "foot" => "feet",
    "tooth" => "teeth",
    "mouse" => "mice",
    "louse" => "lice",
    "ox" => "oxen",
    "zombie" => "zombies",
    "cow" => "cows"
  }

  # Most specific last: the last rule that matches is the one used.
  @rules [
    {~r/$/, "s"},
    {~r/s$/i, "s"},
    {~r/(ax|test)is$/i, "\\1es"},
    {~r/(octop|vir|alumn|fung)us$/i, "\\1i"},
    {~r/(alias|status)$/i, "\\1es"},
    {~r/(bu)s$/i, "\\1ses"},
    {~r/(buffal|tomat|volcan)o$/i, "\\1oes"},
    {~r/([ti])um$/i, "\\1a"},
    {~r/sis$/i, "ses"},
    {~r/(?:([^f])fe|([lr])f)$/i, "\\1\\2ves"},
    {~r/(hive)$/i, "\\1s"},
    {~r/([^aeiouy]|qu)y$/i, "\\1ies"},
    {~r/(x|ch|ss|sh)$/i, "\\1es"},
    {~r/(matr|vert|ind)(?:ix|ex)$/i, "\\1ices"},
    {~r/([ml])ouse$/i, "\\1ice"},
    {~r/(quiz)$/i, "\\1zes"}
  ]

  @doc """
  The plural of the English word at the end of `name`.

      Cratis.Arc.MongoDB.Pluralizer.pluralize("Family")      # "Families"
      Cratis.Arc.MongoDB.Pluralizer.pluralize("ShipStatus")  # "ShipStatuses"
  """
  @spec pluralize(String.t()) :: String.t()
  def pluralize(""), do: ""

  def pluralize(name) do
    {head, word} = split_last_word(name)
    lower = String.downcase(word)

    cond do
      lower in @uncountable -> name
      Map.has_key?(@irregular, lower) -> head <> match_case(word, Map.fetch!(@irregular, lower))
      true -> head <> apply_rules(word)
    end
  end

  # `ShipStatus` is `Ship` and `Status`; `status_code` is `status_` and `code`.
  defp split_last_word(name) do
    case Regex.run(~r/^(.*?)([A-Z]?[a-z0-9]+|[A-Z]+)$/, name) do
      [_, head, word] -> {head, word}
      _ -> {"", name}
    end
  end

  defp apply_rules(word) do
    {regex, replacement} =
      @rules |> Enum.reverse() |> Enum.find(fn {regex, _} -> Regex.match?(regex, word) end)

    Regex.replace(regex, word, replacement, global: false)
  end

  defp match_case(<<first::utf8, _::binary>> = word, plural) do
    if String.upcase(<<first::utf8>>) == <<first::utf8>> and word != String.downcase(word),
      do: String.capitalize(plural),
      else: plural
  end
end
