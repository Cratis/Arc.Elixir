# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.MongoDB.KernelBranchesTest do
  # Branches through Arc against a real Chronicle kernel: the kernel projects the read models of production, a
  # rehearsal and branches into its MongoDB, and Arc reads them through the overlay. Runs only with
  # CHRONICLE_INTEGRATION_CONNECTION_STRING set, and MONGODB_URL pointing at the kernel's MongoDB.
  use ExUnit.Case, async: false

  @moduletag :chronicle_kernel
  @moduletag timeout: 120_000

  alias Cratis.Arc.Branches
  alias Cratis.Arc.MongoDB
  alias Cratis.Chronicle.Branches.{Branch, BranchLease}
  alias Cratis.Chronicle.Testing.Integration
  alias MongoFixtures.Kernel.{Book, BookAdded, BookModel, BookRemoved, BookRetitled}

  @app MongoFixtures.KernelApp
  @client MongoFixtures.Kernel.Chronicle

  setup do
    store = "arcex-branches-#{System.unique_integer([:positive])}"
    url = System.get_env("MONGODB_URL", "mongodb://localhost:27017/?directConnection=true")

    {:ok, _client} =
      Integration.setup_isolated_client(
        [
          event_store: store,
          namespace: "Default",
          event_types: [BookAdded, BookRetitled, BookRemoved],
          read_models: [BookModel],
          discover: false
        ],
        @client
      )

    Application.put_env(:cratis_arc_mongodb, @app, mongodb: [server: url, database: store])
    Cratis.Arc.Application.refresh(@app)
    start_supervised!(@app)
    start_supervised!({Cratis.Arc.MongoDB, application: @app})

    on_exit(fn -> Application.delete_env(:cratis_arc_mongodb, @app) end)
    %{ctx: Cratis.Arc.context(@app)}
  end

  defp lease, do: BranchLease.new([hour: 1], hour: 1)

  defp append(ctx, id, event) do
    {:ok, result} = Cratis.Chronicle.append_with_result(id, event, ctx.chronicle)
    result.sequence_number
  end

  defp titles(ctx), do: {ctx, Book} |> MongoDB.all() |> Enum.map(& &1.title) |> Enum.sort()

  # The kernel projects asynchronously: read until the overlay shows what is expected, or give up.
  defp eventually(ctx, expected, attempts \\ 100) do
    case titles(ctx) do
      ^expected ->
        expected

      other when attempts == 0 ->
        other

      _other ->
        Process.sleep(100)
        eventually(ctx, expected, attempts - 1)
    end
  end

  test "a branch of production reads production as it was at its fork point", %{ctx: ctx} do
    append(ctx, "a", %BookAdded{title: "Alpha"})
    append(ctx, "b", %BookAdded{title: "Beta"})
    append(ctx, "c", %BookAdded{title: "Gamma"})
    assert eventually(ctx, ["Alpha", "Beta", "Gamma"]) == ["Alpha", "Beta", "Gamma"]

    {:ok, branch} = Branches.start(ctx, "Simulation", "simulation-1", lease(), tags: ["pricing"])

    assert %Branch{origin: "Main", status: :active, tags: ["pricing"]} = branch
    assert branch.fork_point > 0
    assert branch.namespace == "Default~main~" <> Branches.suffix(branch)
    assert {:ok, ^branch} = Branches.get(ctx, "Simulation", "simulation-1")

    # Production goes on after the fork.
    append(ctx, "b", %BookRetitled{title: "Beta (changed)"})
    append(ctx, "e", %BookAdded{title: "Epsilon"})

    # The branch adds and removes.
    simulation = Branches.enter(ctx, branch)
    append(simulation, "d", %BookAdded{title: "Delta"})
    append(simulation, "c", %BookRemoved{reason: "simulated"})

    assert eventually(ctx, ["Alpha", "Beta (changed)", "Epsilon", "Gamma"]) ==
             ["Alpha", "Beta (changed)", "Epsilon", "Gamma"]

    assert eventually(simulation, ["Alpha", "Beta", "Delta"]) == ["Alpha", "Beta", "Delta"]
    assert MongoDB.count({simulation, Book}) == 3
    assert MongoDB.find_by_id({simulation, Book}, "c") == nil

    # No branch in a branch.
    assert {:error, %Branches.BranchCannotStartInABranch{}} =
             Branches.start(simulation, "Simulation", "inner", lease())

    # A reactor's context for an event of the branch finds the branch in the catalog.
    assert Branches.of_event(ctx.chronicle, %{namespace: branch.namespace}) == branch

    assert Branches.of_event(ctx.chronicle, %{
             namespace: branch.namespace,
             branch: {"Simulation", "simulation-1"}
           }) == branch

    reactor = Cratis.Arc.context(@app, event_context: %{namespace: branch.namespace})
    assert reactor.branch == branch
    assert MongoDB.count({reactor, Book}) == 3

    assert {:ok, %Branch{status: :active}} = Branches.renew(branch)
    assert {:ok, %Branch{status: :discarded}} = Branches.discard(branch)
    assert {:ok, []} = Branches.get_open(ctx, "Simulation")
  end

  test "a branch of a rehearsal reads the rehearsal under the branch's own documents", %{ctx: ctx} do
    append(ctx, "a", %BookAdded{title: "Alpha"})
    append(ctx, "b", %BookAdded{title: "Beta"})
    append(ctx, "c", %BookAdded{title: "Gamma"})
    assert eventually(ctx, ["Alpha", "Beta", "Gamma"]) == ["Alpha", "Beta", "Gamma"]

    staging = Cratis.Arc.context(@app, rehearsal: "Staging")
    append(staging, "a", %BookRetitled{title: "Alpha (rehearsed)"})
    append(staging, "c", %BookRemoved{reason: "rehearsed"})
    assert eventually(staging, ["Alpha (rehearsed)", "Beta"]) == ["Alpha (rehearsed)", "Beta"]

    {:ok, branch} = Branches.start(staging, "Simulation", "simulation-2", lease())
    assert String.downcase(branch.origin) == "staging"
    assert branch.namespace == "Default~staging~" <> Branches.suffix(branch)

    simulation = Branches.enter(ctx, branch)
    assert Cratis.Arc.Rehearsals.name(simulation) == "Staging"
    append(simulation, "d", %BookAdded{title: "Delta"})
    append(simulation, "b", %BookRemoved{reason: "simulated"})

    # The rehearsal goes on after the branch was started. Chronicle keeps the branch at its fork point: it copies
    # what the rehearsal changes into the branch and records what the rehearsal creates as removed in the branch.
    append(staging, "a", %BookRetitled{title: "Alpha (rehearsed again)"})
    append(staging, "z", %BookAdded{title: "Zeta"})

    assert eventually(staging, ["Alpha (rehearsed again)", "Beta", "Zeta"]) ==
             ["Alpha (rehearsed again)", "Beta", "Zeta"]

    assert eventually(simulation, ["Alpha (rehearsed)", "Delta"]) == [
             "Alpha (rehearsed)",
             "Delta"
           ]

    assert MongoDB.find_by_id({simulation, Book}, "b") == nil
    assert titles(ctx) == ["Alpha", "Beta", "Gamma"]

    # Merging the branch appends its events to the rehearsal and ends the branch.
    assert {:ok, %Branch{status: :merged}} = Branches.merge(branch)

    assert eventually(staging, ["Alpha (rehearsed again)", "Delta", "Zeta"]) ==
             ["Alpha (rehearsed again)", "Delta", "Zeta"]

    assert titles(ctx) == ["Alpha", "Beta", "Gamma"]
  end
end
