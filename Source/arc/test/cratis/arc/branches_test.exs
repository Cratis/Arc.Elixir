# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.BranchesTest do
  # The fixture application and the Chronicle client name are global, so these specs are not async.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Plug.Conn
  import Plug.Test

  alias ArcFixtures.Authors.{AuthorRegistered, Registration.RegisterAuthor}
  alias Cratis.Arc.{Branches, Rehearsals}
  alias Cratis.Arc.Branches.BranchCannotStartInABranch
  alias Cratis.Chronicle.Branches.{Branch, BranchLease}
  alias Cratis.Chronicle.Events.EventContext

  @app ArcRehearsals.ChronicleApp
  @client ArcRehearsals.Chronicle

  setup do
    {spec, _kernel} =
      ArcFixtures.ChronicleKernel.start(@client, test: self(), event_types: [AuthorRegistered])

    start_supervised!(spec)
    :ok = Cratis.Chronicle.Client.await_registration(@client, 5_000)
    start_supervised!(@app)
    assert_receive {:rehearsal_registered, "Default", "Staging", true}
    :ok
  end

  defp lease, do: BranchLease.new([hour: 4], day: 1)

  defp start!(ctx, id, opts \\ []) do
    {:ok, branch} = Branches.start(ctx, "Simulation", id, lease(), opts)
    branch
  end

  defp register(opts) do
    @app
    |> Cratis.Arc.execute(%RegisterAuthor{id: Cratis.Arc.new_id(), name: "Ada"}, opts)
    |> Cratis.Arc.CommandResult.success?()
  end

  defp appended_in do
    assert_receive {:chronicle_testing_appended, _store, namespace, _sequence, _events}
    namespace
  end

  describe "starting a branch" do
    test "work in production starts a branch of production with the application's id, lease and tags" do
      branch = start!(Cratis.Arc.context(@app), "simulation-1", tags: ["pricing"])

      assert_receive {:branch_started, "Default", "Simulation", "simulation-1", "Main",
                      ["pricing"]}

      assert %Branch{
               name: "Simulation",
               id: "simulation-1",
               origin: "Main",
               fork_point: 7,
               tags: ["pricing"],
               status: :active,
               namespace: "Default~main~hrjj3msa7y",
               parent_namespace: "Default"
             } = branch

      assert branch.lease == lease()
    end

    test "work in a rehearsal starts a branch of the rehearsal, registered with its merge setting first" do
      ctx = Cratis.Arc.context(@app, rehearsal: "Staging", tenant: "acme")
      branch = start!(ctx, "simulation-1")

      assert_receive {:rehearsal_registered, "acme", "Staging", true}
      assert_receive {:branch_started, "acme", "Simulation", "simulation-1", "Staging", []}
      assert branch.namespace == "acme~staging~hrjj3msa7y"
      assert branch.parent_namespace == "acme"
    end

    test "a branch of another rehearsal is started with the rehearsal option" do
      start!(Cratis.Arc.context(@app), "simulation-1", rehearsal: "Demo")

      assert_receive {:rehearsal_registered, "Default", "Demo", false}
      assert_receive {:branch_started, "Default", "Simulation", "simulation-1", "Demo", []}
    end

    test "work in a branch cannot start another branch" do
      ctx = Branches.enter(Cratis.Arc.context(@app), start!(Cratis.Arc.context(@app), "outer"))
      assert_receive {:branch_started, _, _, "outer", _, _}

      assert {:error,
              %BranchCannotStartInABranch{name: "Simulation", namespace: namespace} = error} =
               Branches.start(ctx, "Simulation", "inner", lease())

      assert namespace == ctx.branch.namespace
      assert Exception.message(error) =~ "cannot start another branch"
      refute_receive {:branch_started, _, _, "inner", _, _}

      assert {:error, %BranchCannotStartInABranch{}} =
               Branches.start(
                 Cratis.Arc.context(@app, rehearsal: "Staging")
                 |> Map.put(:chronicle, client: @client, namespace: "Default~staging~abcdefghij"),
                 "Simulation",
                 "inner",
                 lease()
               )
    end

    test "a branch is held by a lease" do
      assert {:error, _invalid} =
               Branches.start(Cratis.Arc.context(@app), "Simulation", "s", BranchLease.new(0, 0))
    end
  end

  describe "the catalog" do
    test "a branch is found by its name and id, renewed, discarded and merged" do
      ctx = Cratis.Arc.context(@app, rehearsal: "Staging")
      branch = start!(ctx, "simulation-1")
      start!(Cratis.Arc.context(@app), "simulation-2")

      assert {:ok, %Branch{id: "simulation-1", origin: "Staging"}} =
               Branches.get(Cratis.Arc.context(@app), "Simulation", "simulation-1")

      assert {:ok, nil} = Branches.get(ctx, "Simulation", "unknown")

      assert {:ok, open} = Branches.get_open(ctx, "Simulation")
      assert open |> Enum.map(& &1.id) |> Enum.sort() == ["simulation-1", "simulation-2"]

      assert {:ok, %Branch{status: :active}} = Branches.renew(branch)
      assert_receive {:branch_changed, :Active, "Simulation", "simulation-1"}

      assert {:ok, %Branch{status: :merged}} = Branches.merge(branch, events: [8])
      assert_receive {:branch_changed, :Merged, "Simulation", "simulation-1"}

      assert {:ok, [%Branch{id: "simulation-2"} = other]} = Branches.get_open(ctx, "Simulation")
      assert {:ok, %Branch{status: :discarded}} = Branches.discard(other)
      assert_receive {:branch_changed, :Discarded, "Simulation", "simulation-2"}
    end

    test "merging a rehearsal registers it again with its merge setting on its next use" do
      assert register(rehearsal: "Staging")
      assert appended_in() == "Default~staging"
      refute_receive {:rehearsal_registered, "Default", "Staging", _}

      assert :ok = Branches.merge_rehearsal(Cratis.Arc.context(@app), "Staging", events: [1])
      assert_receive {:rehearsal_merged, "Default", "Staging", [1]}

      assert register(rehearsal: "Staging")
      assert_receive {:rehearsal_registered, "Default", "Staging", true}
      assert appended_in() == "Default~staging"
    end

    test "the suffix of a branch is the one Chronicle names it with" do
      assert Branches.suffix("simulation-1") == "hrjj3msa7y"
      assert Branches.suffix("6c8f0a52-6c55-4bde-9b5c-1b55a1a1b0f1") == "oauy42i236"
      assert Branches.suffix(%Branch{id: "simulation-1"}) == "hrjj3msa7y"
    end
  end

  describe "work in a branch" do
    test "commands append to the branch and run in production for a branch of production" do
      branch = start!(Cratis.Arc.context(@app), "simulation-1")

      assert register(branch: branch)
      assert appended_in() == "Default~main~hrjj3msa7y"

      ctx = Cratis.Arc.context(@app, branch: branch)
      assert Branches.current(ctx) == branch
      assert Branches.in_branch?(ctx)
      assert Rehearsals.name(ctx) == nil
      assert ctx.chronicle[:namespace] == "Default~main~hrjj3msa7y"
    end

    test "a branch of a rehearsal runs in the rehearsal, with its configuration" do
      branch = start!(Cratis.Arc.context(@app, rehearsal: "Staging"), "simulation-1")

      ctx = Branches.enter(Cratis.Arc.context(@app), branch)
      assert Rehearsals.name(ctx) == "Staging"
      assert ctx.chronicle[:namespace] == "Default~staging~hrjj3msa7y"

      assert register(branch: branch)
      assert appended_in() == "Default~staging~hrjj3msa7y"
      refute Branches.in_branch?(Cratis.Arc.context(@app, rehearsal: "Staging"))
    end

    test "the rehearsal the work runs in is kept when the branch is of it" do
      branch = start!(Cratis.Arc.context(@app, rehearsal: "Staging"), "simulation-1")
      ctx = Cratis.Arc.context(@app, rehearsal: "Staging")

      assert Branches.enter(ctx, branch).rehearsal == ctx.rehearsal
      assert Rehearsals.name(Branches.enter(ctx, start!(Cratis.Arc.context(@app), "s2"))) == nil
    end

    test "a branch of another tenant is not entered" do
      branch = start!(Cratis.Arc.context(@app, tenant: "acme"), "simulation-1")

      assert_raise ArgumentError, ~r/belongs to 'acme'/, fn ->
        Branches.enter(Cratis.Arc.context(@app), branch)
      end

      assert Branches.enter(Cratis.Arc.context(@app, tenant: "acme"), branch).chronicle[
               :namespace
             ] ==
               "acme~main~hrjj3msa7y"
    end

    test "work in a branch enters it again but no other branch" do
      branch = start!(Cratis.Arc.context(@app), "simulation-1")
      other = start!(Cratis.Arc.context(@app), "simulation-2")
      ctx = Cratis.Arc.context(@app, branch: branch)

      assert Branches.enter(ctx, branch) == ctx
      assert_raise ArgumentError, ~r/cannot enter/, fn -> Branches.enter(ctx, other) end
    end

    test "a caller never selects a branch: the branch header is ignored" do
      conn =
        conn(
          :post,
          "/api/authors/registration/register-author",
          Jason.encode!(%{"id" => Cratis.Arc.new_id(), "name" => "Ada"})
        )
        |> put_req_header("content-type", "application/json")
        |> put_req_header("x-cratis-branch", "Default~main~hrjj3msa7y")
        |> Cratis.Arc.Plug.call(Cratis.Arc.Plug.init(application: @app))

      assert conn.status == 200
      assert appended_in() == "Default"
    end
  end

  describe "a reactor handling an event of a branch" do
    defp event(namespace, branch),
      do: %EventContext{namespace: namespace, branch: branch, correlation_id: Cratis.Arc.new_id()}

    test "enters the branch the event names, and its commands append to it" do
      branch = start!(Cratis.Arc.context(@app, rehearsal: "Staging"), "simulation-1")
      ec = event(branch.namespace, {"Simulation", "simulation-1"})

      ctx = Cratis.Arc.context(@app, event_context: ec)
      assert ctx.branch == branch
      assert Rehearsals.name(ctx) == "Staging"

      assert register(event_context: ec)
      assert appended_in() == "Default~staging~hrjj3msa7y"
    end

    test "finds the branch by its namespace when the event does not name it" do
      branch = start!(Cratis.Arc.context(@app), "simulation-1")

      ctx = Cratis.Arc.context(@app, event_context: event("Default~main~hrjj3msa7y", nil))
      assert ctx.branch == branch
      assert ctx.chronicle[:namespace] == "Default~main~hrjj3msa7y"
    end

    test "still appends to a branch Chronicle does not know, without its fork point" do
      previous = Logger.level()
      Logger.configure(level: :warning)
      on_exit(fn -> Logger.configure(level: previous) end)

      log =
        capture_log([level: :warning], fn ->
          ctx = Cratis.Arc.context(@app, event_context: event("Default~main~abcdefghij", nil))
          assert %Branch{origin: "Main", fork_point: nil} = ctx.branch
          assert ctx.chronicle[:namespace] == "Default~main~abcdefghij"
        end)

      assert log =~ "not in Chronicle's catalog"
    end

    test "an event of production or of a rehearsal enters no branch" do
      assert Cratis.Arc.context(@app, event_context: event("Default", nil)).branch == nil
      assert Cratis.Arc.context(@app, event_context: event("Default~staging", nil)).branch == nil
    end
  end
end
