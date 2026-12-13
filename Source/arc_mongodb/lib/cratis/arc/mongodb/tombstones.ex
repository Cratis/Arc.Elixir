# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.MongoDB.Tombstones do
  @moduledoc """
  Where the read models a rehearsal removed from production's are recorded, and which they are.

  The default, `Cratis.Arc.MongoDB.Tombstones.Chronicle`, reads them where Chronicle keeps them. Configure
  another with `mongodb: [tombstones: MyApp.Tombstones]` when Chronicle's event store databases are named
  differently, for example with a database prefix.
  """

  alias Cratis.Arc.MongoDB.{Collection, Overlay}

  @doc """
  The database and collection holding the tombstones of a layer for the collection, or `nil` when there are
  none to read.
  """
  @callback location(Collection.t(), Overlay.layer()) :: {String.t(), String.t()} | nil

  @doc "The canonical keys of production's documents the layer removed from the collection."
  @callback removed(Collection.t(), Overlay.layer()) :: [String.t()]
end

defmodule Cratis.Arc.MongoDB.Tombstones.Chronicle do
  @moduledoc """
  The tombstones of a rehearsal where Chronicle keeps them: the collection `branch-tombstones` of the
  rehearsal's own event store database, `{database}+es+{namespace}~{rehearsal}`, where `database` is the
  configured database (the event store), and `namespace` the tenant (`Default` for the default tenant). A
  tombstone holds the `suffix` (the rehearsal), the `container` (production's collection) and the canonical
  `key`. This is the location of Arc for .NET (`ChronicleMongoDBReadModelTombstones`).
  """

  @behaviour Cratis.Arc.MongoDB.Tombstones

  alias Cratis.Arc.MongoDB.Collection

  @collection "branch-tombstones"
  @default_namespace "Default"

  @doc "The collection Chronicle keeps tombstones in."
  @spec collection_name() :: String.t()
  def collection_name, do: @collection

  @impl true
  def location(%Collection{} = collection, %{rehearsal: rehearsal}) do
    options = Cratis.Arc.MongoDB.Options.fetch!(collection.app)

    namespace =
      if Cratis.Arc.Tenancy.default?(collection.tenant),
        do: @default_namespace,
        else: collection.tenant

    {"#{options.database}+es+#{namespace}~#{rehearsal}", @collection}
  end

  @impl true
  def removed(%Collection{} = collection, layer) do
    {database, name} = location(collection, layer)
    filter = %{"suffix" => layer.suffix, "container" => collection.name}

    collection.topology
    |> Mongo.find(name, filter, database: database, projection: %{"key" => 1, "_id" => 0})
    |> case do
      {:error, error} -> raise error
      cursor -> for %{"key" => key} when is_binary(key) <- cursor, do: key
    end
  end
end
