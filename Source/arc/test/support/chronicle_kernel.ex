# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule ArcFixtures.ChronicleKernel do
  @moduledoc false
  # A Chronicle client against Chronicle's in-memory kernel that also answers RegisterRehearsal, which the
  # in-memory kernel does not model. Every registration is sent to the test process as
  # `{:rehearsal_registered, namespace, rehearsal, allow_merge}`; registrations of the names in `:refuse` fail.
  # Appends reach the test as `{:chronicle_testing_appended, event_store, namespace, sequence, wire_events}`.
  # It also keeps a branch catalog the way the kernel does (StartBranch, GetBranch, GetOpenBranches, AllBranches,
  # RenewBranch, DiscardBranch, MergeBranch), sending `{:branch_started, namespace, name, id, origin, tags}` and
  # `{:branch_changed, status, name, id}`, and `{:rehearsal_merged, namespace, rehearsal, events}` for
  # MergeRehearsal. A branch forks at sequence number 7 and is addressed as `{namespace}~{origin}~{suffix}`.

  alias Cratis.Chronicle.Testing.InMemoryKernel

  @doc "The child specification of a client named `name`, and the kernel it talks to."
  def start(name, opts) do
    test = Keyword.fetch!(opts, :test)
    event_types = Keyword.get(opts, :event_types, [])
    namespace = Keyword.get(opts, :namespace, "Default")

    {:ok, kernel} =
      InMemoryKernel.start_link(
        event_store: "arc-test",
        namespace: namespace,
        event_types: event_types
      )

    :ok = InMemoryKernel.subscribe(kernel, test)
    {:ok, catalog} = Agent.start_link(fn -> %{} end)

    channel = %GRPC.Channel{
      host: "chronicle-testing",
      port: 0,
      adapter_payload: %{conn_pid: kernel},
      interceptors: [
        {InMemoryKernel.Interceptor, [kernel: kernel]},
        {__MODULE__.Rehearsals,
         [test: test, refuse: Keyword.get(opts, :refuse, []), catalog: catalog]}
      ]
    }

    spec =
      {Cratis.Chronicle.Client,
       name: name,
       connection_string: "chronicle://in-memory",
       event_store: "arc-test",
       namespace: namespace,
       event_types: event_types,
       discover: false,
       drift_policy: :ignore,
       connect_fun: fn _target, _grpc_opts -> {:ok, channel} end,
       disconnect_fun: fn _channel -> :ok end}

    {spec, kernel}
  end

  defmodule Rehearsals do
    @moduledoc false
    alias Cratis.Chronicle.Contracts.Branches.{
      AllBranchesRequest,
      BranchInformationResponse,
      DiscardBranchRequest,
      GetBranchRequest,
      GetOpenBranchesRequest,
      MergeBranchRequest,
      MergeRehearsalRequest,
      RegisterRehearsalRequest,
      RenewBranchRequest,
      StartBranchRequest
    }

    @fork_point 7

    def call(stream, %RegisterRehearsalRequest{} = request, _next, opts) do
      send(
        opts[:test],
        {:rehearsal_registered, Map.get(request, :Namespace), Map.get(request, :Rehearsal),
         Map.get(request, :AllowMerge)}
      )

      if Map.get(request, :Rehearsal) in opts[:refuse],
        do: reply(stream, IsAuthorized: false, AuthorizationFailureReason: "refused"),
        else: reply(stream, IsAuthorized: true)
    end

    def call(stream, %StartBranchRequest{} = request, _next, opts) do
      namespace = request."Namespace"
      origin = request."Origin"

      send(
        opts[:test],
        {:branch_started, namespace, request."Name", request."Id", origin, request."Tags"}
      )

      information = %BranchInformationResponse{
        Name: request."Name",
        Id: request."Id",
        Kind: :Branch,
        Origin: origin,
        ForkPoint: @fork_point,
        Tags: request."Tags",
        LeaseDuration: request."LeaseDuration",
        GracePeriod: request."GracePeriod",
        Status: :Active,
        Suffix: Cratis.Arc.Branches.suffix(request."Id"),
        Namespace:
          Enum.join(
            [namespace, String.downcase(origin), Cratis.Arc.Branches.suffix(request."Id")],
            "~"
          )
      }

      Agent.update(
        opts[:catalog],
        &Map.put(&1, {namespace, request."Name", request."Id"}, information)
      )

      reply(stream, IsAuthorized: true)
    end

    def call(stream, %GetBranchRequest{} = request, _next, opts) do
      key = {request."Namespace", request."Name", request."Id"}
      reply(stream, IsAuthorized: true, Data: Agent.get(opts[:catalog], &Map.get(&1, key)))
    end

    def call(stream, %GetOpenBranchesRequest{} = request, _next, opts) do
      branches =
        opts[:catalog]
        |> catalog(request."Namespace")
        |> Enum.filter(
          &(&1."Name" == request."Name" and &1."Status" in [:Active, :Expiring, :Expired])
        )

      reply(stream, IsAuthorized: true, Data: branches)
    end

    def call(stream, %AllBranchesRequest{} = request, _next, opts),
      do: reply(stream, IsAuthorized: true, Data: catalog(opts[:catalog], request."Namespace"))

    def call(stream, %RenewBranchRequest{} = request, _next, opts),
      do: change(stream, request, :Active, opts)

    def call(stream, %DiscardBranchRequest{} = request, _next, opts),
      do: change(stream, request, :Discarded, opts)

    def call(stream, %MergeBranchRequest{} = request, _next, opts),
      do: change(stream, request, :Merged, opts)

    def call(stream, %MergeRehearsalRequest{} = request, _next, opts) do
      send(
        opts[:test],
        {:rehearsal_merged, request."Namespace", request."Rehearsal", request."SequenceNumbers"}
      )

      reply(stream, IsAuthorized: true)
    end

    def call(stream, request, next, _opts), do: next.(stream, request)

    defp catalog(catalog, namespace) do
      catalog
      |> Agent.get(& &1)
      |> Enum.filter(fn {{ns, _name, _id}, _branch} -> ns == namespace end)
      |> Enum.map(&elem(&1, 1))
    end

    defp change(stream, request, status, opts) do
      key = {request."Namespace", request."Name", request."Id"}
      send(opts[:test], {:branch_changed, status, request."Name", request."Id"})

      Agent.update(
        opts[:catalog],
        &Map.update!(&1, key, fn branch -> %{branch | Status: status} end)
      )

      reply(stream, IsAuthorized: true)
    end

    defp reply(stream, fields) do
      response = struct(stream.response_mod, fields)
      {:ok, response.__struct__.decode(response.__struct__.encode(response))}
    end
  end
end
