# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.MongoDB.Watch do
  @moduledoc """
  Makes observable queries follow a MongoDB collection.

  Use `Cratis.Arc.MongoDB.watch/1` in an `@observe` declaration:

      @observe many: true, watch: [Cratis.Arc.MongoDB.watch(Library.Books.Book)]
      def live_books(_args, ctx), do: {:ok, Cratis.Arc.MongoDB.all({ctx, Library.Books.Book})}

  A subscription resolves the collection for **its own tenant** and listens there, so each tenant
  of an application sees only the changes of its own database, and a placement from
  `Cratis.Arc.MongoDB.ConnectionResolver` is followed.

  One change stream is open per database (and server) however many queries observe it: see
  `Cratis.Arc.MongoDB.Watcher`. A change to a watched collection re-runs the query; bursts are debounced
  by `Cratis.Arc.Subscription`. Observation is not an event log: it says *that* the collection changed, and
  the query decides what to send. It needs a replica set or a sharded cluster.

  In a rehearsal or a branch a subscription also follows each layer's collection and the tombstones it keeps with
  its event store data, so a change to what the rehearsal or branch sees re-runs the query, see
  `Cratis.Arc.MongoDB.Overlay`. A subscription runs in a branch when its context does: requests never select one,
  so that is a subscription your code starts with a context from `Cratis.Arc.Branches.enter/2`.
  """

  @behaviour Cratis.Arc.Watch

  @doc false
  @spec registry(module()) :: atom()
  def registry(app), do: Module.concat(app, MongoDB.Observers)

  @impl true
  def subscribe(document, %Cratis.Arc.Context{} = ctx, owner) do
    if owner != self(),
      do:
        raise(
          ArgumentError,
          "Cratis.Arc.MongoDB.Watch.subscribe/3 must run in the observing process."
        )

    collection = Cratis.Arc.MongoDB.collection(ctx, document)
    watched = watched(collection)
    keys = Enum.map(watched, &{&1.connection, &1.database, &1.name})
    for key <- keys, do: {:ok, _} = Registry.register(registry(ctx.application), key, document)

    case ensure(watched) do
      :ok ->
        {:ok, {ctx.application, keys}}

      {:error, reason} ->
        unsubscribe({ctx.application, keys})
        {:error, reason}
    end
  rescue
    exception -> {:error, Exception.message(exception)}
  end

  @impl true
  def unsubscribe({app, keys}) do
    for key <- List.wrap(keys), do: Registry.unregister(registry(app), key)
    :ok
  end

  # Production's collection and, in a rehearsal or branch, each layer's collection and tombstones.
  defp watched(%Cratis.Arc.MongoDB.Collection{overlay: []} = collection), do: [collection]

  defp watched(collection) do
    tombstones = Cratis.Arc.MongoDB.Options.fetch!(collection.app).tombstones

    layers =
      Enum.flat_map(collection.overlay, fn layer ->
        own = %{collection | name: Cratis.Arc.MongoDB.Overlay.name_in(collection.name, layer)}

        case tombstones.location(collection, layer) do
          {database, name} -> [own, %{collection | database: database, name: name}]
          nil -> [own]
        end
      end)

    Enum.uniq_by([collection | layers], &{&1.database, &1.name})
  end

  defp ensure(collections) do
    collections
    |> Enum.uniq_by(& &1.database)
    |> Enum.reduce_while(:ok, fn collection, :ok ->
      case Cratis.Arc.MongoDB.Watcher.ensure(collection) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end
end
