# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.MongoDB.BranchOverlayTest do
  use MongoFixtures.Case

  alias Cratis.Arc.MongoDB
  alias Cratis.Arc.MongoDB.{Codec, Overlay, Tombstones}
  alias Cratis.Chronicle.Branches.Branch
  alias MongoFixtures.Books.Book

  @a "11111111-1111-4111-8111-111111111111"
  @b "22222222-2222-4222-8222-222222222222"
  @c "33333333-3333-4333-8333-333333333333"
  @d "44444444-4444-4444-8444-444444444444"
  @e "55555555-5555-4555-8555-555555555555"
  @z "66666666-6666-4666-8666-666666666666"

  # The suffix Chronicle gives the branch with the id "simulation-1".
  @suffix "hrjj3msa7y"
  @fork_point 5

  defp branch(origin, namespace) do
    %Branch{
      name: "Simulation",
      id: "simulation-1",
      origin: origin,
      fork_point: @fork_point,
      namespace: "#{namespace}~#{String.downcase(origin)}~#{@suffix}",
      parent_namespace: namespace
    }
  end

  defp in_branch(origin, tenant \\ nil),
    do:
      Cratis.Arc.context(MongoFixtures.App,
        tenant: tenant,
        branch: branch(origin, tenant || "Default")
      )

  defp base(ctx), do: ctx |> MongoDB.database() |> String.split("+") |> hd()

  # A document as Chronicle stores it: stamped with the sequence number of the last event it handled.
  defp stored(ctx, collection, %Book{} = book, last_handled) do
    c = MongoDB.collection(ctx, Book)
    doc = Codec.to_document(book, c.policy)

    doc =
      if last_handled,
        do: Map.put(doc, "__lastHandledEventSequenceNumber", Decimal.new(last_handled)),
        else: doc

    {:ok, _} = Mongo.insert_one(c.topology, collection, doc, database: c.database)
  end

  defp tombstone(ctx, database, collection, suffix, key) do
    c = MongoDB.collection(ctx, Book)

    {:ok, _} =
      Mongo.insert_one(
        c.topology,
        collection,
        %{
          "_id" => %{"suffix" => suffix, "container" => "books", "key" => key},
          "suffix" => suffix,
          "container" => "books",
          "key" => key
        },
        database: database
      )
  end

  defp titles(books), do: books |> Enum.map(& &1.title) |> Enum.sort()

  describe "a branch of production" do
    setup %{ctx: ctx} do
      stored(ctx, "books", %Book{id: @a, title: "Alpha", copies: 1}, 3)

      # Production changed Beta after the fork; Chronicle copied the version at the fork into the branch.
      stored(ctx, "books", %Book{id: @b, title: "Beta (changed)", copies: 1}, 8)
      stored(ctx, "books~#{@suffix}", %Book{id: @b, title: "Beta", copies: 1}, 4)
      stored(ctx, "books", %Book{id: @c, title: "Gamma", copies: 1}, nil)
      # Created in production after the fork.
      stored(ctx, "books", %Book{id: @e, title: "Epsilon", copies: 1}, 9)
      # Created in the branch, and Gamma removed in it.
      stored(ctx, "books~#{@suffix}", %Book{id: @d, title: "Delta", copies: 2}, 6)
      tombstone(ctx, "#{base(ctx)}+es+Default", "branch-tombstones~#{@suffix}", @suffix, @c)
      # Tombstones of other layers are not the branch's.
      tombstone(ctx, "#{base(ctx)}+es+Default", "branch-tombstones~#{@suffix}", "other", @a)
      :ok
    end

    test "reads production as it was at the fork point, under the branch's own documents", %{
      ctx: ctx
    } do
      branch = in_branch("Main")

      assert titles(MongoDB.all({branch, Book})) == ["Alpha", "Beta", "Delta"]
      assert MongoDB.count({branch, Book}) == 3
      assert MongoDB.count({branch, Book}, %{copies: 2}) == 1
      assert MongoDB.find_by_id({branch, Book}, @b).title == "Beta"
      assert MongoDB.find_by_id({branch, Book}, @c) == nil
      assert MongoDB.find_by_id({branch, Book}, @e) == nil

      page = MongoDB.page({branch, Book}, %{}, page_size: 2, sort: [title: :desc])
      assert page.total == 3
      assert Enum.map(page.items, & &1.title) == ["Delta", "Beta"]

      # Production never sees the branch.
      assert titles(MongoDB.all({ctx, Book})) == ["Alpha", "Beta (changed)", "Epsilon", "Gamma"]
    end

    test "writes in a branch go to production's collection", %{ctx: ctx} do
      {:ok, _} = MongoDB.insert({in_branch("Main"), Book}, %Book{id: @z, title: "Zeta"})
      assert "Zeta" in titles(MongoDB.all({ctx, Book}))
    end
  end

  describe "a branch of a rehearsal" do
    setup %{ctx: ctx} do
      for {id, title} <- [{@a, "Alpha"}, {@b, "Beta"}, {@c, "Gamma"}],
          do: stored(ctx, "books", %Book{id: id, title: title, copies: 1}, 2)

      # Production and the rehearsal after the branch was started: the branch sees the rehearsal live.
      stored(ctx, "books", %Book{id: @e, title: "Epsilon", copies: 1}, 99)
      stored(ctx, "books~staging", %Book{id: @z, title: "Zeta", copies: 1}, 120)
      stored(ctx, "books~staging", %Book{id: @a, title: "Alpha (rehearsed)", copies: 1}, 121)
      tombstone(ctx, "#{base(ctx)}+es+Default~staging", "branch-tombstones", "staging", @c)

      # The branch created Delta and removed Alpha and Beta.
      stored(ctx, "books~staging~#{@suffix}", %Book{id: @d, title: "Delta", copies: 1}, 1)
      branch_tombstones = "branch-tombstones~#{@suffix}"
      database = "#{base(ctx)}+es+Default~staging"
      tombstone(ctx, database, branch_tombstones, "staging~#{@suffix}", @a)
      tombstone(ctx, database, branch_tombstones, "staging~#{@suffix}", @b)
      :ok
    end

    test "reads the rehearsal as it is now, under the branch's own documents", %{ctx: ctx} do
      branch = in_branch("Staging")

      assert titles(MongoDB.all({branch, Book})) == ["Delta", "Epsilon", "Zeta"]
      assert MongoDB.count({branch, Book}) == 3
      assert MongoDB.find_by_id({branch, Book}, @a) == nil

      staging = Cratis.Arc.context(MongoFixtures.App, rehearsal: "Staging")

      assert titles(MongoDB.all({staging, Book})) == [
               "Alpha (rehearsed)",
               "Beta",
               "Epsilon",
               "Zeta"
             ]

      assert titles(MongoDB.all({ctx, Book})) == ["Alpha", "Beta", "Epsilon", "Gamma"]
    end

    test "a tenant's branch reads the tenant's database and tombstones" do
      acme = tenant("acme")
      stored(acme, "books", %Book{id: @a, title: "Acme Alpha"}, 1)
      stored(acme, "books", %Book{id: @b, title: "Acme Beta"}, 1)
      stored(acme, "books~staging~#{@suffix}", %Book{id: @d, title: "Acme Delta"}, 1)

      tombstone(
        acme,
        "#{base(acme)}+es+acme~staging",
        "branch-tombstones~#{@suffix}",
        "staging~#{@suffix}",
        @b
      )

      assert titles(MongoDB.all({in_branch("Staging", "acme"), Book})) == [
               "Acme Alpha",
               "Acme Delta"
             ]
    end
  end

  describe "the layers of a branch" do
    test "a branch of production is one layer read at its fork point" do
      assert Overlay.of(in_branch("Main")) == [
               %{rehearsal: nil, branch: @suffix, suffix: @suffix, fork_point: @fork_point}
             ]
    end

    test "a branch of a rehearsal is the branch over the rehearsal, read live" do
      assert Overlay.of(in_branch("Staging")) == [
               %{
                 rehearsal: "staging",
                 branch: @suffix,
                 suffix: "staging~#{@suffix}",
                 fork_point: nil
               },
               Overlay.layer("staging")
             ]
    end

    test "the tombstones of each layer are where Chronicle keeps them", %{ctx: ctx} do
      c = MongoDB.collection(ctx, Book)
      base = base(ctx)
      [production_branch] = Overlay.of(in_branch("Main"))
      [rehearsal_branch, rehearsal] = Overlay.of(in_branch("Staging"))

      assert Tombstones.Chronicle.location(c, production_branch) ==
               {"#{base}+es+Default", "branch-tombstones~#{@suffix}"}

      assert Tombstones.Chronicle.location(c, rehearsal_branch) ==
               {"#{base}+es+Default~staging", "branch-tombstones~#{@suffix}"}

      assert Tombstones.Chronicle.location(c, rehearsal) ==
               {"#{base}+es+Default~staging", "branch-tombstones"}
    end

    test "production is read at the fork point before the layers are unioned" do
      [_without, fork, mark | _rest] =
        Overlay.stages("books", Overlay.of(in_branch("Main")), [["k"]])

      assert fork == %{
               "$match" => %{
                 "$or" => [
                   %{"__lastHandledEventSequenceNumber" => %{"$exists" => false}},
                   %{"__lastHandledEventSequenceNumber" => %{"$lte" => @fork_point}}
                 ]
               }
             }

      assert mark == %{"$set" => %{"__cratisOverlayLayer" => 1}}

      refute Enum.any?(
               Overlay.stages("books", Overlay.of(in_branch("Staging")), [[], []]),
               &match?(%{"$match" => %{"$or" => _}}, &1)
             )
    end
  end

  describe "observing in a branch" do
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

    test "a query re-runs when the branch's documents or tombstones change", %{ctx: ctx} do
      stored(ctx, "books", %Book{id: @a, title: "Alpha"}, 1)
      stored(ctx, "books", %Book{id: @b, title: "Beta"}, 1)

      subscribe(in_branch("Main"))
      assert eventually(["Alpha", "Beta"]) == ["Alpha", "Beta"]

      stored(ctx, "books~#{@suffix}", %Book{id: @d, title: "Delta"}, 6)
      assert eventually(["Alpha", "Beta", "Delta"]) == ["Alpha", "Beta", "Delta"]

      tombstone(ctx, "#{base(ctx)}+es+Default", "branch-tombstones~#{@suffix}", @suffix, @a)
      assert eventually(["Beta", "Delta"]) == ["Beta", "Delta"]
    end
  end
end
