# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.ChangeSet do
  @moduledoc """
  What changed between two results of an observable query: the items that were `added`, the items
  that were `replaced` (same identity, different content) and the items that were `removed`.

  A change set knows nothing about where the data came from. The hubs use it to send a delta over
  the wire (`transferMode: "delta"`), and `Cratis.Arc.LiveView.stream_observable/6` uses it to drive a
  Phoenix stream, so the same comparison serves both, whatever persistence the query reads.

  Items are matched on an identity member. By default it is the member named `id` in any case (`id`,
  `Id`, `ID`), the way the .NET client matches them; `:key` names another one (`:sequence_number`
  matches `sequenceNumber` and `sequence_number`). Items are maps or structs, with atom or string
  keys. When an item of either result has no such member the items cannot be matched, `identity?` is
  `false`, and the change set lists additions and removals only, never a replacement.
  """

  defstruct added: [], replaced: [], removed: [], identity?: true

  @type t :: %__MODULE__{
          added: [map()],
          replaced: [map()],
          removed: [map()],
          identity?: boolean()
        }

  @doc """
  The change set from `previous` to `current`. A `previous` of `nil` is the first emission: everything
  is added.

  ## Options

    * `:key` - the identity member, by default the one named `id` in any case
  """
  @spec diff([map()] | nil, [map()], keyword()) :: t()
  def diff(previous, current, opts \\ []) when is_list(current) do
    key = opts[:key]
    identity? = Enum.all?(current ++ (previous || []), &has_identity?(&1, key))

    cond do
      previous == nil ->
        %__MODULE__{added: current, identity?: identity?}

      identity? ->
        before = Map.new(previous, &{identity(&1, key), &1})
        now = Map.new(current, &{identity(&1, key), &1})

        %__MODULE__{
          added: for(item <- current, not Map.has_key?(before, identity(item, key)), do: item),
          replaced:
            for(
              item <- current,
              Map.has_key?(before, identity(item, key)),
              Map.fetch!(before, identity(item, key)) != item,
              do: item
            ),
          removed: for(item <- previous, not Map.has_key?(now, identity(item, key)), do: item),
          identity?: true
        }

      true ->
        %__MODULE__{added: current -- previous, removed: previous -- current, identity?: false}
    end
  end

  @doc "Whether nothing changed."
  @spec empty?(t()) :: boolean()
  def empty?(%__MODULE__{added: [], replaced: [], removed: []}), do: true
  def empty?(%__MODULE__{}), do: false

  @doc """
  Whether a query's request makes the position of an item matter, so a delta cannot describe it: it asks for a sort
  or for a page (`:sort_by`, `:page_size`). The hubs and LiveView streams send the whole result again then.
  """
  @spec ordered?(keyword()) :: boolean()
  def ordered?(opts), do: opts[:sort_by] not in [nil, ""] or opts[:page_size] not in [nil, 0]

  @doc "The wire form: `%{\"added\" => ..., \"replaced\" => ..., \"removed\" => ...}`."
  @spec to_wire(t()) :: %{String.t() => [map()]}
  def to_wire(%__MODULE__{added: added, replaced: replaced, removed: removed}),
    do: %{"added" => added, "replaced" => replaced, "removed" => removed}

  defp has_identity?(item, key) when is_map(item), do: identity_member(item, key) != nil
  defp has_identity?(_item, _key), do: false

  defp identity(item, key), do: Map.fetch!(item, identity_member(item, key))

  defp identity_member(item, nil),
    do: Enum.find(Map.keys(item), &(normalize(&1) == "id"))

  defp identity_member(item, key) do
    wanted = normalize(key)
    Enum.find(Map.keys(item), &(normalize(&1) == wanted))
  end

  defp normalize(name), do: name |> to_string() |> String.replace("_", "") |> String.downcase()
end
