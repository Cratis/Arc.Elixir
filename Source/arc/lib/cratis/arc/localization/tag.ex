# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.Localization.Tag do
  @moduledoc false

  # Elixir does not ship a BCP 47 validator. Validate the full tag before stripping
  # suffixes; in particular, do not implicitly rewrite deprecated language codes.
  @concrete ~r/\A([a-z]{2,3}(?:-[a-z]{3}){0,3}|[a-z]{4,8})(-[a-z]{4})?(-(?:[a-z]{2}|[0-9]{3}))?((?:-(?:[a-z0-9]{5,8}|[0-9][a-z0-9]{3}))*)((?:-[a-wy-z0-9](?:-[a-z0-9]{2,8})+)*)(?:-x(?:-[a-z0-9]{1,8})+)?\z/

  def base(tag) do
    with [language, script, region, variants, _extensions] <- parts(tag),
         do: language <> script <> region <> variants
  end

  def canonical_base(tag) do
    with [language, script, region, variants, _extensions] <- parts(tag),
         true <- byte_size(language <> script <> region <> variants) == byte_size(tag) do
      language <> canonical_script(script) <> String.upcase(region, :ascii) <> variants
    else
      _ -> nil
    end
  end

  defp parts(tag) when is_binary(tag) and byte_size(tag) <= 35 do
    tag = String.downcase(tag, :ascii)

    with true <- length(:binary.matches(tag, "-")) < 8,
         [_, _, _, variants, extensions] = parts <-
           Regex.run(@concrete, tag, capture: :all_but_first),
         true <- unique?(subtags(variants)),
         true <- unique?(Enum.filter(subtags(extensions), &(byte_size(&1) == 1))) do
      parts
    else
      _ -> nil
    end
  end

  defp parts(_), do: nil

  defp subtags(suffix), do: String.split(suffix, "-", trim: true)
  defp unique?(values), do: length(values) == MapSet.size(MapSet.new(values))
  defp canonical_script(""), do: ""
  defp canonical_script("-" <> script), do: "-" <> String.capitalize(script)
end
