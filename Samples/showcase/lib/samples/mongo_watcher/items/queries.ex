# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Samples.MongoWatcher.Items.Queries do
  @moduledoc "Queries over the watcher items."

  use Cratis.Arc.ReadModel,
    model: Samples.MongoWatcher.WatcherItem

  allow_anonymous()

  alias Samples.MongoWatcher.{WatcherItem, WatcherNote}

  @doc """
  Observes all items. Re-runs when the items **or the notes** change: both collections are watched
  through the one change stream of the tenant's database.
  """
  observe :watch_all,
    many: true,
    watch: [Cratis.Arc.MongoDB.watch(WatcherItem), Cratis.Arc.MongoDB.watch(WatcherNote)] do
    {:ok, Cratis.Arc.MongoDB.all({ctx, WatcherItem}, sort: [created_at: :asc])}
  end

  @doc "Observes all items, re-running only when an item changes."
  observe :observe_all, many: true, watch: [Cratis.Arc.MongoDB.watch(WatcherItem)] do
    {:ok, Cratis.Arc.MongoDB.all({ctx, WatcherItem}, sort: [created_at: :asc])}
  end

  @doc "The items as a page: paging and sorting happen in MongoDB."
  query :paged, many: true do
    {:ok, Cratis.Arc.MongoDB.page({ctx, WatcherItem}, %{})}
  end
end
