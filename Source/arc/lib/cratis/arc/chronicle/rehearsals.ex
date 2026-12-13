# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.Chronicle.Rehearsals do
  @moduledoc """
  The data of a rehearsal in Chronicle: its own event store, registered with its merge setting.

  Work in a rehearsal addresses the namespace Chronicle keeps the rehearsal as, `{namespace}~{rehearsal}` in
  lowercase, where the namespace is the tenant's (production's). Arc puts it in `ctx.chronicle`, so the events
  a command returns are appended to the rehearsal, Chronicle records `EventContext.rehearsal` for them, and read
  models read through `ctx.chronicle` read the rehearsal over production. Production is never touched.

  Before Arc appends in a rehearsal it registers the rehearsal in that namespace with its merge setting
  (`chronicle: [allow_merge: true]`, off by default), once per client, namespace and rehearsal. When the
  application starts, every declared rehearsal is registered in the namespace of the Chronicle client, once that
  client has started (before the Arc application) and connected. A failed registration is logged and tried again on the next append; Chronicle registers a
  rehearsal on its first append anyway, with merging off, so the work goes on.

  ## Reactors and reducers in a rehearsal

  A Chronicle client observes the namespace it was started for. Start one client per declared rehearsal, next to
  your production client, to run your reactors and reducers in each rehearsal:

      children =
        [{Cratis.Chronicle.Client, chronicle}] ++
          Cratis.Arc.Chronicle.Rehearsals.clients(MyApp.Arc, chronicle) ++
          [MyApp.Arc]

  A reactor handling an event of a rehearsal reads the rehearsal from the event context: build the Arc context
  with `Cratis.Arc.context(MyApp.Arc, event_context: event_context)` to run commands in the event's tenant and
  rehearsal, and read its configuration with `Cratis.Arc.Rehearsals.Configuration.get_env/4`.
  """

  use GenServer

  require Logger

  alias Cratis.Arc.Rehearsals
  alias Cratis.Arc.Rehearsals.{Context, Rehearsal}
  alias Cratis.Chronicle.Branches

  @separator "~"
  @default_namespace "Default"
  @default_client Cratis.Chronicle.Client
  @await_client 60_000

  @doc """
  The namespace Chronicle keeps a rehearsal of `namespace` as, `{namespace}~{rehearsal lowercased}`, or
  `namespace` itself for production (`nil`).
  """
  @spec namespace(String.t(), Rehearsal.t() | String.t() | nil) :: String.t()
  def namespace(namespace, nil), do: namespace
  def namespace(namespace, %Rehearsal{name: name}), do: namespace(namespace, name)

  def namespace(namespace, name) when is_binary(name),
    do: Branches.rehearsal_namespace(namespace, name)

  @doc "The production namespace of a namespace: the part before a rehearsal or branch suffix."
  @spec production_of(String.t()) :: String.t()
  def production_of(namespace) when is_binary(namespace),
    do: namespace |> String.split(@separator, parts: 2) |> hd()

  @doc """
  The physical name of the rehearsal a namespace addresses, or `nil` for production or a branch of production
  (`{namespace}~main~{branch}`).
  """
  @spec rehearsal_of(String.t() | nil) :: String.t() | nil
  def rehearsal_of(namespace) when is_binary(namespace) do
    case String.split(namespace, @separator) do
      [_production, rehearsal] when rehearsal != "" -> rehearsal
      [_production, "main", _branch] -> nil
      [_production, rehearsal, _branch] when rehearsal != "" -> rehearsal
      _other -> nil
    end
  end

  def rehearsal_of(_namespace), do: nil

  @doc """
  The Chronicle options of work in `rehearsal`: `chronicle` (the options of production, with the tenant's
  namespace when it is not the default one) with the namespace of the rehearsal. Production's options are
  returned unchanged.
  """
  @spec scope(keyword(), Context.t() | Rehearsal.t() | nil) :: keyword()
  def scope(chronicle, %Context{rehearsal: rehearsal}), do: scope(chronicle, rehearsal)
  def scope(chronicle, nil), do: chronicle

  def scope(chronicle, %Rehearsal{} = rehearsal) do
    Keyword.put(chronicle, :namespace, namespace(production_namespace(chronicle), rehearsal))
  end

  @doc """
  The production namespace of Chronicle options: their `:namespace`, or the namespace of their client, or
  `"Default"` while the client has not started.
  """
  @spec production_namespace(keyword()) :: String.t()
  def production_namespace(chronicle) do
    namespace =
      case Keyword.get(chronicle, :namespace) do
        nil -> client_namespace(client(chronicle))
        namespace -> namespace
      end

    production_of(namespace)
  end

  defp client(chronicle), do: Keyword.get(chronicle, :client, @default_client)

  defp client_namespace(client) do
    case started(client) do
      %{namespace: namespace} when is_binary(namespace) -> namespace
      _not_started -> @default_namespace
    end
  end

  defp started(client), do: :persistent_term.get({Cratis.Chronicle.Client, client}, nil)

  @doc """
  Makes sure the rehearsal of a context is registered with Chronicle, with its merge setting, in the namespace
  the context works in. Production needs nothing. A failure is logged and tried again on the next call.
  """
  @spec ensure_registered(Cratis.Arc.Context.t()) :: :ok
  def ensure_registered(
        %Cratis.Arc.Context{rehearsal: %Context{rehearsal: %Rehearsal{} = rehearsal}} = ctx
      ) do
    chronicle = ctx.chronicle
    register(ctx.application, client(chronicle), production_namespace(chronicle), rehearsal)
  end

  def ensure_registered(%Cratis.Arc.Context{}), do: :ok

  @doc """
  Makes sure `rehearsal` is registered with Chronicle, with its merge setting, in the production namespace of the
  tenant a context works in, as `ensure_registered/1` does for the context's own rehearsal.
  """
  @spec ensure_registered(Cratis.Arc.Context.t(), Rehearsal.t()) :: :ok
  def ensure_registered(%Cratis.Arc.Context{} = ctx, %Rehearsal{} = rehearsal) do
    chronicle = ctx.chronicle
    register(ctx.application, client(chronicle), production_namespace(chronicle), rehearsal)
  end

  @doc """
  Forgets that a rehearsal was registered in the production namespace of a context, after Chronicle deleted it
  by merging it: its next use registers it again, with its merge setting.
  """
  @spec forget(Cratis.Arc.Context.t(), String.t()) :: :ok
  def forget(%Cratis.Arc.Context{} = ctx, rehearsal) when is_binary(rehearsal) do
    chronicle = ctx.chronicle

    case table(ctx.application) do
      nil ->
        :ok

      table ->
        :ets.delete(
          table,
          {client(chronicle), production_namespace(chronicle), String.downcase(rehearsal)}
        )

        :ok
    end
  end

  @doc """
  Registers every rehearsal `app` declares in the namespace of its Chronicle client. Does nothing while that
  client has not started: each rehearsal is then registered before its first append.
  """
  @spec register_all(module()) :: :ok
  def register_all(app) do
    chronicle = Cratis.Arc.Application.state(app).config[:chronicle] || []
    client = client(chronicle)

    if started(client) do
      namespace = production_namespace(chronicle)
      Enum.each(Rehearsals.all(app), &register(app, client, namespace, &1))
    end

    :ok
  end

  defp register(app, client, namespace, %Rehearsal{} = rehearsal) do
    key = {client, namespace, Rehearsal.physical_name(rehearsal)}
    table = table(app)

    if registered?(table, key) do
      :ok
    else
      result =
        Branches.register_rehearsal(rehearsal.name,
          client: client,
          namespace: namespace,
          allow_merge: rehearsal.allow_merge
        )

      case result do
        :ok ->
          remember(table, key)

          Logger.info(
            "Registered the rehearsal '#{rehearsal.name}' of '#{namespace}' with Chronicle (merge allowed: #{rehearsal.allow_merge})"
          )

        {:error, reason} ->
          not_registered(rehearsal, namespace, inspect(reason))
      end

      :ok
    end
  rescue
    exception -> not_registered(rehearsal, namespace, Exception.message(exception))
  catch
    :exit, reason -> not_registered(rehearsal, namespace, inspect(reason))
  end

  defp not_registered(rehearsal, namespace, reason) do
    Logger.warning(
      "The rehearsal '#{rehearsal.name}' of '#{namespace}' could not be registered with Chronicle; it is tried again " <>
        "on the next append, and Chronicle registers it on its first append with merging off: #{reason}"
    )

    :ok
  end

  defp registered?(nil, _key), do: false
  defp registered?(table, key), do: :ets.member(table, key)

  defp remember(nil, _key), do: :ok
  defp remember(table, key), do: :ets.insert(table, {key}) && :ok

  # The registrations are remembered while the application runs; without it running nothing is remembered.
  defp table(app) do
    name = table_name(app)
    if :ets.whereis(name) == :undefined, do: nil, else: name
  end

  defp table_name(app), do: Module.concat(app, ChronicleRehearsals)

  @doc """
  The child specifications of one Chronicle client per rehearsal `app` declares, each started with `client_opts`
  (the options of your production client) and the `:rehearsal` option. Each client observes its rehearsal, so
  your reactors and reducers run there as they run in production. They are named after the production client:
  `Cratis.Chronicle.Client.Rehearsals.Staging` for the default one.
  """
  @spec clients(module(), keyword()) :: [Supervisor.child_spec()]
  def clients(app, client_opts) do
    base = Keyword.get(client_opts, :name, @default_client)

    for rehearsal <- Rehearsals.all(app) do
      name = client_name(base, rehearsal.name)

      Supervisor.child_spec(
        {Cratis.Chronicle.Client,
         Keyword.merge(client_opts, name: name, rehearsal: rehearsal.name)},
        id: {Cratis.Chronicle.Client, name}
      )
    end
  end

  @doc "The name of the Chronicle client `clients/2` starts for a rehearsal."
  @spec client_name(atom(), String.t()) :: atom()
  def client_name(base, rehearsal), do: Module.concat([base, "Rehearsals", rehearsal])

  # -- The process remembering the registrations -------------------------------------------------

  @doc false
  def child_spec(app),
    do: %{id: {__MODULE__, app}, start: {__MODULE__, :start_link, [app]}}

  @doc false
  def start_link(app), do: GenServer.start_link(__MODULE__, app)

  @impl true
  def init(app) do
    :ets.new(table_name(app), [:set, :public, :named_table, read_concurrency: true])
    {:ok, app, {:continue, :register}}
  end

  # Registering at startup waits for the client to connect and register, in this process, so the application
  # starts without waiting for Chronicle. A client that does not come up is no failure: every rehearsal is
  # registered before its first append anyway.
  @impl true
  def handle_continue(:register, app) do
    chronicle = Cratis.Arc.Application.state(app).config[:chronicle] || []
    client = client(chronicle)

    if started(client) do
      case Cratis.Chronicle.Client.await_registration(client, @await_client) do
        :ok ->
          register_all(app)

        {:error, reason} ->
          Logger.info(
            "The declared rehearsals are registered with Chronicle before their first append: the client did not register in time (#{inspect(reason)})"
          )
      end
    end

    {:noreply, app}
  catch
    :exit, _reason -> {:noreply, app}
  end
end
