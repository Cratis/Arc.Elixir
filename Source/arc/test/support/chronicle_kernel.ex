# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule ArcFixtures.ChronicleKernel do
  @moduledoc false
  # A Chronicle client against Chronicle's in-memory kernel that also answers RegisterRehearsal, which the
  # in-memory kernel does not model. Every registration is sent to the test process as
  # `{:rehearsal_registered, namespace, rehearsal, allow_merge}`; registrations of the names in `:refuse` fail.
  # Appends reach the test as `{:chronicle_testing_appended, event_store, namespace, sequence, wire_events}`.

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

    channel = %GRPC.Channel{
      host: "chronicle-testing",
      port: 0,
      adapter_payload: %{conn_pid: kernel},
      interceptors: [
        {InMemoryKernel.Interceptor, [kernel: kernel]},
        {__MODULE__.Rehearsals, [test: test, refuse: Keyword.get(opts, :refuse, [])]}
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
    alias Cratis.Chronicle.Contracts.Branches.RegisterRehearsalRequest

    def call(stream, %RegisterRehearsalRequest{} = request, _next, opts) do
      send(
        opts[:test],
        {:rehearsal_registered, Map.get(request, :Namespace), Map.get(request, :Rehearsal),
         Map.get(request, :AllowMerge)}
      )

      response =
        if Map.get(request, :Rehearsal) in opts[:refuse],
          do:
            struct(stream.response_mod,
              IsAuthorized: false,
              AuthorizationFailureReason: "refused"
            ),
          else: struct(stream.response_mod, IsAuthorized: true)

      {:ok, response.__struct__.decode(response.__struct__.encode(response))}
    end

    def call(stream, request, next, _opts), do: next.(stream, request)
  end
end
