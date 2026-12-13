# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.MongoDB.Overlay do
  @moduledoc """
  The read-model overlay of a rehearsal or a branch: what a read there sees is its own documents over its
  origin's, the way Chronicle stores them.

  Chronicle projects the read models of a rehearsal into the read-model database of the tenant, in a collection
  named after production's with the rehearsal's name appended in lowercase: `books~staging` next to `books`. A
  branch's collection has the branch's suffix (`Cratis.Arc.Branches.suffix/1`) instead, after the rehearsal's for a
  branch of a rehearsal: `books~hrjj3msa7y`, `books~staging~hrjj3msa7y`. What a rehearsal or branch removed from
  what it sees it records as tombstones with its event store data, one document per removed key with its `suffix`
  (the layer) and `container` (production's collection), see `Cratis.Arc.MongoDB.Tombstones`.

  The layers of a read, nearest first:

  | Work in | Layers |
  | --- | --- |
  | Production | none |
  | A rehearsal | the rehearsal |
  | A branch of production | the branch, over production as it was at the branch's fork point |
  | A branch of a rehearsal | the branch, then the rehearsal as it is now |

  A read runs as one aggregation over production's collection:

    1. production's documents, less those any layer removed; for a branch of production only those production
       had at the fork point (`__lastHandledEventSequenceNumber` missing or at most the fork point)
    2. `$unionWith` each layer's collection, less what a nearer layer removed
    3. one document per `_id`, the nearest layer's first
    4. the filter, sorting, skipping and limiting of the read

  Writes, indexes and observation work on production's collection; an observable query in a rehearsal or branch
  also follows each layer's collection and tombstones. This is the overlay of Arc for .NET
  (`MongoDBOverlayPipeline`).
  """

  alias Cratis.Arc.MongoDB.{Codec, Collection}

  @layer "__cratisOverlayLayer"
  @document "__cratisOverlayDocument"
  @separator "~"
  @last_handled "__lastHandledEventSequenceNumber"

  @typedoc """
  A layer:

    * `:rehearsal` - the physical (lowercase) name of the rehearsal it belongs to, `nil` for a branch of production
    * `:branch` - the suffix of the branch, `nil` for the rehearsal itself
    * `:suffix` - what its collections are named with: the rehearsal, the branch, or `{rehearsal}~{branch}`
    * `:fork_point` - for a branch of production, the sequence number production is read at; `nil` otherwise
  """
  @type layer :: %{
          required(:rehearsal) => String.t() | nil,
          required(:suffix) => String.t(),
          optional(:branch) => String.t() | nil,
          optional(:fork_point) => non_neg_integer() | nil
        }

  @typedoc "The overlay of a collection: its layers, nearest first; empty in production."
  @type t :: [layer()]

  @doc """
  The overlay of the work of a context: the layers of the branch it runs in, else one layer for a rehearsal, none
  for production.
  """
  @spec of(Cratis.Arc.Context.t()) :: t()
  def of(%Cratis.Arc.Context{branch: %Cratis.Chronicle.Branches.Branch{} = branch}),
    do: branch(branch)

  def of(%Cratis.Arc.Context{} = ctx) do
    case Cratis.Arc.Rehearsals.name(ctx) do
      nil -> []
      name -> [layer(String.downcase(name))]
    end
  end

  @doc "The layer of a rehearsal, by its physical name."
  @spec layer(String.t()) :: layer()
  def layer(rehearsal),
    do: %{rehearsal: rehearsal, branch: nil, suffix: rehearsal, fork_point: nil}

  @doc """
  The layers of a branch: the branch over production at its fork point for a branch of production, the branch
  over its rehearsal for a branch of a rehearsal.
  """
  @spec branch(Cratis.Chronicle.Branches.Branch.t()) :: t()
  def branch(%Cratis.Chronicle.Branches.Branch{} = branch) do
    suffix = branch_suffix(branch)

    case Cratis.Arc.Branches.rehearsal(branch) do
      nil ->
        [%{rehearsal: nil, branch: suffix, suffix: suffix, fork_point: branch.fork_point}]

      rehearsal ->
        [
          %{
            rehearsal: rehearsal,
            branch: suffix,
            suffix: rehearsal <> @separator <> suffix,
            fork_point: nil
          },
          layer(rehearsal)
        ]
    end
  end

  # The suffix Chronicle addresses the branch with, the last part of its namespace; from its id when the kernel
  # gave no namespace.
  defp branch_suffix(%{namespace: namespace} = branch) do
    case String.split(namespace || "", @separator) do
      [_production, _origin, suffix] when suffix != "" -> suffix
      _other -> Cratis.Arc.Branches.suffix(branch)
    end
  end

  @doc "The field Chronicle stamps a read model with the sequence number of the last event it handled."
  @spec last_handled_field() :: String.t()
  def last_handled_field, do: @last_handled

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
      at_fork_point(layers) ++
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

  # A branch of production reads production as it was at its fork point: what production changed or created
  # after it is left out; Chronicle copied the version before each change into the branch.
  defp at_fork_point(layers) do
    case Enum.find_value(layers, &Map.get(&1, :fork_point)) do
      nil ->
        []

      fork_point ->
        [
          %{
            "$match" => %{
              "$or" => [
                %{@last_handled => %{"$exists" => false}},
                %{@last_handled => %{"$lte" => fork_point}}
              ]
            }
          }
        ]
    end
  end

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
