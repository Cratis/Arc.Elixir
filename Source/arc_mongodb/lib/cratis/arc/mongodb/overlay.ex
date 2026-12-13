# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.MongoDB.Overlay do
  @moduledoc """
  The read-model overlay of a rehearsal: what a read in a rehearsal sees is the rehearsal's own documents over
  production's, the way Chronicle stores them.

  Chronicle projects the read models of a rehearsal into the read-model database of the tenant, in a collection
  named after production's with the rehearsal's name appended in lowercase: `books~staging` next to `books`. What
  the rehearsal removed from production's documents it records as tombstones in its own event store database,
  `{database}+es+{namespace}~{rehearsal}`, collection `branch-tombstones`, one document per removed key with its
  `suffix` (the rehearsal) and `container` (production's collection), see `Cratis.Arc.MongoDB.Tombstones`.

  A read in a rehearsal runs as one aggregation over production's collection:

    1. production's documents, less those the rehearsal removed
    2. `$unionWith` the rehearsal's collection
    3. one document per `_id`, the rehearsal's first
    4. the filter, sorting, skipping and limiting of the read

  Writes, indexes and observation work on production's collection; an observable query in a rehearsal also
  follows the rehearsal's collection and its tombstones. This is the overlay of Arc for .NET
  (`MongoDBOverlayPipeline`).
  """

  alias Cratis.Arc.MongoDB.{Codec, Collection}

  @layer "__cratisOverlayLayer"
  @document "__cratisOverlayDocument"
  @separator "~"

  @typedoc "A layer: the rehearsal it reads, by its physical name (lowercase)."
  @type layer :: %{rehearsal: String.t(), suffix: String.t()}

  @typedoc "The overlay of a collection: its layers, the rehearsal's first; empty in production."
  @type t :: [layer()]

  @doc "The overlay of the work of a context: one layer for a rehearsal, none for production."
  @spec of(Cratis.Arc.Context.t()) :: t()
  def of(%Cratis.Arc.Context{} = ctx) do
    case Cratis.Arc.Rehearsals.name(ctx) do
      nil -> []
      name -> [layer(String.downcase(name))]
    end
  end

  @doc "The layer of a rehearsal, by its physical name."
  @spec layer(String.t()) :: layer()
  def layer(rehearsal), do: %{rehearsal: rehearsal, suffix: rehearsal}

  @doc "The name of a collection in a layer: `books~staging`."
  @spec name_in(String.t(), layer()) :: String.t()
  def name_in(name, %{suffix: suffix}), do: name <> @separator <> suffix

  @doc """
  The stages that overlay a collection, given the ids each layer removed (in the order of the layers), before
  the stages of the read itself.
  """
  @spec stages(String.t(), t(), [[term()]]) :: [term()]
  def stages(_name, [], _removed), do: []

  def stages(name, layers, removed) do
    count = length(layers)

    unions =
      for {layer, index} <- Enum.with_index(layers) do
        pipeline = without(removed |> Enum.take(index) |> Enum.concat()) ++ [mark(index)]
        %{"$unionWith" => [{"coll", name_in(name, layer)}, {"pipeline", pipeline}]}
      end

    without(removed |> Enum.take(count) |> Enum.concat()) ++
      [mark(count)] ++
      unions ++
      [
        %{"$sort" => [{"_id", 1}, {@layer, 1}]},
        %{"$group" => [{"_id", "$_id"}, {@document, %{"$first" => "$$ROOT"}}]},
        %{"$replaceWith" => "$" <> @document},
        %{"$unset" => @layer}
      ]
  end

  defp mark(layer), do: %{"$set" => %{@layer => layer}}

  defp without([]), do: []
  defp without(ids), do: [%{"$match" => %{"_id" => %{"$nin" => Enum.uniq(ids)}}}]

  @doc """
  The stored ids of canonical keys a rehearsal removed: each key as a string, and as the stored form of the
  document's id when the key converts to it (a UUID, an ObjectId or an integer).
  """
  @spec ids(Collection.t(), [String.t()]) :: [term()]
  def ids(%Collection{} = collection, keys) do
    Enum.flat_map(keys, fn key -> Enum.uniq([key | typed(collection, key)]) end)
  end

  defp typed(collection, key) do
    type =
      Enum.find_value(Codec.fields(collection.document, collection.policy), fn field ->
        if field.key == "_id", do: field.type
      end)

    case type do
      :integer ->
        case Integer.parse(key) do
          {value, ""} -> [value]
          _other -> []
        end

      _other ->
        [Codec.encode_id(collection.document, key, collection.policy)]
    end
  rescue
    _not_an_id -> []
  end
end
