# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Samples.ObservableCollectionWithGuid.Queries do
  @moduledoc "Queries over the observable collection with GUID identities."

  use Cratis.Arc.ReadModel,
    model: Samples.ObservableCollectionWithGuid.ObservableCollectionWithGuidItem

  allow_anonymous()

  @doc "Observes the current collection."
  observe :all, many: true, topics: ["observable-collection-with-guid"] do
    {:ok, Samples.Store.get(:observable_collection_with_guid)}
  end
end
