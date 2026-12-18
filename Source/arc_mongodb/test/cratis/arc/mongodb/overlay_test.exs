# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.MongoDB.OverlayTest do
  use MongoFixtures.Case

  alias Cratis.Arc.MongoDB
  alias Cratis.Arc.MongoDB.{Codec, Overlay}
  alias MongoFixtures.Books.Book

  @a "11111111-1111-4111-8111-111111111111"
  @b "22222222-2222-4222-8222-222222222222"
  @c "33333333-3333-4333-8333-333333333333"
  @d "44444444-4444-4444-8444-444444444444"

  defp staging(tenant \\ nil),
    do: Cratis.Arc.context(MongoFixtures.App, rehearsal: "Staging", tenant: tenant)

  # What Chronicle projects for the rehearsal: its own documents, and tombstones for what it removed.
  defp in_rehearsal(ctx, %Book{} = book) do
    c = MongoDB.collection(ctx, Book)
    doc = Codec.to_document(book, c.policy)
    {:ok, _} = Mongo.insert_one(c.topology, "books~staging", doc, database: c.database)
  end

  defp removed_in_rehearsal(ctx, namespace, key) do
    c = MongoDB.collection(ctx, Book)

    {:ok, _} =
      Mongo.insert_one(
        c.topology,
        "branch-tombstones",
        %{
          "_id" => %{"suffix" => "staging", "container" => "books", "key" => key},
          "suffix" => "staging",
          "container" => "books",
          "key" => key
        },
        database: "#{c.database |> String.split("+") |> hd()}+es+#{namespace}~staging"
      )
  end

  defp titles(books), do: books |> Enum.map(& &1.title) |> Enum.sort()

  setup %{ctx: ctx} do
    for {id, title} <- [{@a, "Alpha"}, {@b, "Beta"}, {@c, "Gamma"}],
        do: {:ok, _} = MongoDB.insert({ctx, Book}, %Book{id: id, title: title, copies: 1})

    :ok
  end

  test "a read in a rehearsal sees the rehearsal's documents over production's", %{ctx: ctx} do
    in_rehearsal(ctx, %Book{id: @b, title: "Beta (rehearsed)", copies: 2})
    in_rehearsal(ctx, %Book{id: @d, title: "Delta", copies: 2})
    removed_in_rehearsal(ctx, "Default", @c)

    assert titles(MongoDB.all({staging(), Book})) == ["Alpha", "Beta (rehearsed)", "Delta"]
    assert MongoDB.count({staging(), Book}) == 3
    assert MongoDB.count({staging(), Book}, %{copies: 2}) == 2
    assert MongoDB.find_by_id({staging(), Book}, @b).title == "Beta (rehearsed)"
    assert MongoDB.find_by_id({staging(), Book}, @c) == nil
    assert MongoDB.find_one({staging(), Book}, %{title: "Delta"}).id == @d

    assert Enum.map(
             MongoDB.find({staging(), Book}, %{}, sort: [title: :desc], skip: 1, limit: 1),
             & &1.title
           ) ==
             ["Beta (rehearsed)"]

    page = MongoDB.page({staging(), Book}, %{}, page_size: 2, sort: [title: :asc])
    assert page.total == 3
    assert Enum.map(page.items, & &1.title) == ["Alpha", "Beta (rehearsed)"]

    # Production never sees the rehearsal.
    assert titles(MongoDB.all({ctx, Book})) == ["Alpha", "Beta", "Gamma"]
  end

  for {limit, expected} <- [{0, ["Alpha", "Beta", "Gamma"]}, {-2, ["Alpha", "Beta"]}] do
    test "applies limit #{limit} to a rehearsal read" do
      books = MongoDB.find({staging(), Book}, %{}, sort: [title: :asc], limit: unquote(limit))

      assert Enum.map(books, & &1.title) == unquote(expected)
    end
  end

  test "a rehearsal without documents of its own reads production's", %{ctx: ctx} do
    assert titles(MongoDB.all({staging(), Book})) == ["Alpha", "Beta", "Gamma"]
    assert MongoDB.count({staging(), Book}) == 3
    assert MongoDB.collection(ctx, Book).overlay == []
    assert MongoDB.collection(staging(), Book).overlay == [Overlay.layer("staging")]
  end

  test "a tenant's rehearsal overlays the tenant's database and reads its own tombstones" do
    acme = tenant("acme")
    {:ok, _} = MongoDB.insert({acme, Book}, %Book{id: @a, title: "Acme Alpha"})
    {:ok, _} = MongoDB.insert({acme, Book}, %Book{id: @b, title: "Acme Beta"})
    in_rehearsal(acme, %Book{id: @d, title: "Acme Delta"})
    removed_in_rehearsal(acme, "acme", @b)
    removed_in_rehearsal(acme, "Default", @a)

    assert titles(MongoDB.all({staging("acme"), Book})) == ["Acme Alpha", "Acme Delta"]
  end

  test "writes in a rehearsal go to production's collection", %{ctx: ctx} do
    {:ok, _} = MongoDB.insert({staging(), Book}, %Book{id: @d, title: "Delta"})
    assert titles(MongoDB.all({ctx, Book})) == ["Alpha", "Beta", "Delta", "Gamma"]
  end

  test "the overlay stages put the rehearsal's documents first and drop what it removed" do
    assert Overlay.stages("books", [], []) == []

    [match, mark, union, sort, group, replace, unset] =
      Overlay.stages("books", [Overlay.layer("staging")], [["k"]])

    assert match == %{"$match" => %{"_id" => %{"$nin" => ["k"]}}}
    assert mark == %{"$set" => %{"__cratisOverlayLayer" => 1}}

    assert union == %{
             "$unionWith" => [
               {"coll", "books~staging"},
               {"pipeline", [%{"$set" => %{"__cratisOverlayLayer" => 0}}]}
             ]
           }

    assert sort == %{"$sort" => [{"_id", 1}, {"__cratisOverlayLayer", 1}]}

    assert group == %{
             "$group" => [{"_id", "$_id"}, {"__cratisOverlayDocument", %{"$first" => "$$ROOT"}}]
           }

    assert replace == %{"$replaceWith" => "$__cratisOverlayDocument"}
    assert unset == %{"$unset" => "__cratisOverlayLayer"}
  end

  describe "observing in a rehearsal" do
    defp subscribe(ctx) do
      [{descriptor, query}] =
        for d <- Cratis.Arc.Application.artifacts(MongoFixtures.App).read_models,
            q <- d.queries,
            q.name == :live_books,
            do: {d, q}

      spec = %{
        owner: self(),
        id: :live,
        descriptor: descriptor,
        query: query,
        args: %{},
        ctx: ctx,
        opts: []
      }

      {:ok, pid} = Cratis.Arc.Subscription.start(MongoFixtures.App, spec)
      pid
    end

    defp eventually(expected, attempts \\ 20) do
      assert_receive {:arc_query_result, :live, result}, 5_000
      titles = Enum.map(result.data || [], & &1.title)

      if titles == expected or attempts == 0,
        do: titles,
        else: eventually(expected, attempts - 1)
    end

    test "a query re-runs when the rehearsal's documents or tombstones change", %{ctx: ctx} do
      subscribe(staging())
      assert eventually(["Alpha", "Beta", "Gamma"]) == ["Alpha", "Beta", "Gamma"]

      in_rehearsal(ctx, %Book{id: @d, title: "Delta"})

      assert eventually(["Alpha", "Beta", "Delta", "Gamma"]) == [
               "Alpha",
               "Beta",
               "Delta",
               "Gamma"
             ]

      removed_in_rehearsal(ctx, "Default", @a)
      assert eventually(["Beta", "Delta", "Gamma"]) == ["Beta", "Delta", "Gamma"]
    end
  end
end
