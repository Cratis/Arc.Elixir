# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Samples.MongoWatcher.Notes.Queries do
  @moduledoc "Queries over the watcher notes."

  use Cratis.Arc.ReadModel,
    model: Samples.MongoWatcher.WatcherNote

  allow_anonymous()

  alias Samples.MongoWatcher.{WatcherItem, WatcherNote}

  @doc "Observes all notes. Re-runs when the notes or the items change."
  observe :watch_all,
    many: true,
    watch: [Cratis.Arc.MongoDB.watch(WatcherNote), Cratis.Arc.MongoDB.watch(WatcherItem)] do
    {:ok, Cratis.Arc.MongoDB.all({ctx, WatcherNote}, sort: [created_at: :asc])}
  end

  @doc "Observes all notes, re-running only when a note changes."
  observe :observe_all, many: true, watch: [Cratis.Arc.MongoDB.watch(WatcherNote)] do
    {:ok, Cratis.Arc.MongoDB.all({ctx, WatcherNote}, sort: [created_at: :asc])}
  end
end
