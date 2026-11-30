# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Samples.LiveFeed.Queries do
  @moduledoc "Queries over the live feed."

  use Cratis.Arc.ReadModel, model: Samples.LiveFeed.LiveFeed
  allow_anonymous()

  alias Samples.Store

  @doc "Observes all messages in the live feed."
  observe :all, many: true, topics: ["live-feed"] do
    {:ok, Store.get(:live_feed)}
  end

  @doc "Observes the messages posted by one author."
  observe :by_author, params: [author: :string], many: true, topics: ["live-feed"] do
    {:ok, Enum.filter(Store.get(:live_feed), &(&1.author == author))}
  end
end
