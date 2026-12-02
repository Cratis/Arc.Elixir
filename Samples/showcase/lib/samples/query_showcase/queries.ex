# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Samples.QueryShowcase.Queries do
  @moduledoc """
  The four kinds of query: observable and regular, each returning one item or a collection.
  """

  use Cratis.Arc.ReadModel,
    model: Samples.QueryShowcase.ShowcaseItem

  allow_anonymous()

  alias Samples.{QueryShowcase.ShowcaseItem, Store}

  @doc "Observable, one item: streams the latest showcase item."
  observe :latest, many: false, topics: ["showcase"] do
    tick = Store.get(:showcase)
    {:ok, %ShowcaseItem{id: max(tick, 1), name: label(tick), updated_at: DateTime.utc_now()}}
  end

  @doc "Observable, a collection: streams the full list. Shared by subscribers through the query cache."
  observe :all, many: true, topics: ["showcase"] do
    {:ok, items(Store.get(:showcase))}
  end

  @doc "Regular, one item by identifier."
  query :by_id, params: [id: :integer], many: false do
    {:ok, %ShowcaseItem{id: id, name: "Item ##{id}", updated_at: DateTime.utc_now()}}
  end

  @doc "Regular, a fixed collection."
  query :get_all, many: true do
    {:ok,
     for id <- 1..5 do
       %ShowcaseItem{id: id, name: "Static Item ##{id}", updated_at: DateTime.utc_now()}
     end}
  end

  defp label(0), do: "Initial"
  defp label(tick), do: "Update ##{tick}"

  defp items(tick) do
    suffix = if tick == 0, do: "", else: " (v#{tick})"
    names = ["Alpha", "Beta", "Gamma"] ++ if(tick == 0, do: [], else: ["Delta"])

    for {name, index} <- Enum.with_index(names, 1) do
      %ShowcaseItem{id: index, name: name <> suffix, updated_at: DateTime.utc_now()}
    end
  end
end
