# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.Branches do
  @moduledoc """
  Branches of the work an Arc application does in Chronicle: temporary forks of the event store, for
  long-running processes and simulations. What is appended in a branch stays out of production until the branch
  is merged.

      lease = Cratis.Chronicle.Branches.BranchLease.new([hour: 4], [day: 1])
      {:ok, branch} = Cratis.Arc.Branches.start(ctx, "Simulation", simulation_id, lease, tags: ["pricing"])

      Cratis.Arc.execute(MyApp.Arc, %ChangePrice{product: product_id, price: 42}, branch: branch)

      simulation = Cratis.Arc.Branches.enter(ctx, branch)
      prices = Cratis.Arc.MongoDB.all({simulation, Price})

  It is Arc's counterpart of .NET's `IBranches`. Every function works on the branch catalog of the production
  namespace of the tenant the context works in, through the Chronicle client the application appends with.

    * **Branch of a rehearsal.** A branch started while the work runs in a rehearsal is a branch of that
      rehearsal: it sees the rehearsal, not production. The rehearsal is registered with its merge setting first.
      `start/5` takes `rehearsal:` to start a branch of another rehearsal.
    * **No branch in a branch.** Work that runs in a branch cannot start another one: `start/5` returns
      `{:error, %Cratis.Arc.Branches.BranchCannotStartInABranch{}}`.
    * **Never selected by a caller.** Arc ignores the `x-cratis-branch` header. Only code enters a branch, with
      `enter/2` or the `:branch` option of `Cratis.Arc.context/2`, `Cratis.Arc.execute/3` and
      `Cratis.Arc.query/5`.

  ## Work in a branch

  `enter/2` returns the context of work in the branch:

    * the commands it runs append to the branch (`ctx.chronicle` addresses the branch's namespace), and Chronicle
      read models read through `ctx.chronicle` read the branch over its origin;
    * it runs in the branch's origin: production for a branch of production, the rehearsal for a branch of a
      rehearsal, with that rehearsal's configuration;
    * `cratis_arc_mongodb` reads see the branch's read models over its origin's: a branch of production reads
      production as it was when the branch was started (its fork point), a branch of a rehearsal reads the
      rehearsal as it is now; what the branch removed is hidden.

  A reactor that runs in a branch (it opts in with `runs_in_branch:` on a Chronicle client started for the
  branch) builds its context with `Cratis.Arc.context(MyApp.Arc, event_context: event_context)`, which enters the
  branch the event was appended in.
  """

  alias Cratis.Arc.Chronicle.Rehearsals, as: ChronicleRehearsals
  alias Cratis.Arc.Context
  alias Cratis.Arc.Rehearsals
  alias Cratis.Arc.Rehearsals.Rehearsal
  alias Cratis.Chronicle.Branches.{Branch, BranchLease}
  alias Cratis.Chronicle.Connections.Connection
  alias Cratis.Chronicle.Contracts.Branches.{AllBranchesRequest, Branches}
  alias Cratis.Chronicle.WireResult

  require Logger

  @main "Main"
  @separator "~"
  @default_client Cratis.Chronicle.Client
  @suffix_length 10
  @alphabet ~c"abcdefghijklmnopqrstuvwxyz234567"

  @doc """
  Starts a branch with the application's `name` (what kind of work it holds) and `id` (unique among the branches
  with the name, to get it back with `get/3`), held by `lease`, which is required.

  A branch started while `ctx` runs in a rehearsal is a branch of that rehearsal; otherwise it is a branch of
  production. Refused with `Cratis.Arc.Branches.BranchCannotStartInABranch` when `ctx` runs in a branch.

  ## Options

    * `:tags` - a list of strings
    * `:rehearsal` - the name of the rehearsal to start the branch from, instead of the one `ctx` runs in
  """
  @spec start(Context.t(), String.t(), String.t(), BranchLease.t(), keyword()) ::
          {:ok, Branch.t()} | {:error, term()}
  def start(%Context{} = ctx, name, id, lease, opts \\ [])
      when is_binary(name) and is_binary(id) do
    if in_branch?(ctx) do
      {:error, %__MODULE__.BranchCannotStartInABranch{name: name, namespace: namespace(ctx)}}
    else
      rehearsal = origin(ctx, Keyword.get(opts, :rehearsal))
      if rehearsal, do: ChronicleRehearsals.ensure_registered(ctx, rehearsal)

      origin_opts = if rehearsal, do: [rehearsal: rehearsal.name], else: []

      Cratis.Chronicle.Branches.start(
        name,
        id,
        lease,
        [tags: Keyword.get(opts, :tags, [])] ++ origin_opts ++ production(ctx)
      )
    end
  end

  defp origin(ctx, nil), do: Rehearsals.current(ctx).rehearsal

  defp origin(ctx, name) when is_binary(name),
    do: Rehearsals.running_as(ctx.application, name).rehearsal

  @doc "Gets a branch by its name and id, `{:ok, nil}` when there is none."
  @spec get(Context.t(), String.t(), String.t()) :: {:ok, Branch.t() | nil} | {:error, term()}
  def get(%Context{} = ctx, name, id) when is_binary(name) and is_binary(id),
    do: Cratis.Chronicle.Branches.get(name, id, production(ctx))

  @doc "Gets the open branches with a name: those that are active, expiring or expired."
  @spec get_open(Context.t(), String.t()) :: {:ok, [Branch.t()]} | {:error, term()}
  def get_open(%Context{} = ctx, name) when is_binary(name),
    do: Cratis.Chronicle.Branches.get_open(name, production(ctx))

  @doc "Renews the lease of a branch, which also makes an expired branch writable again."
  @spec renew(Branch.t()) :: {:ok, Branch.t()} | {:error, term()}
  defdelegate renew(branch), to: Cratis.Chronicle.Branches

  @doc "Discards a branch on purpose, which ends it."
  @spec discard(Branch.t()) :: {:ok, Branch.t()} | {:error, term()}
  defdelegate discard(branch), to: Cratis.Chronicle.Branches

  @doc """
  Merges a branch into its origin, which ends it. Merging appends the branch's events to the origin with a
  reference to the event each came from, never changes what the origin has, and is rejected as a whole when the
  origin changed an event source after the branch last saw it.

  Options: `:events` - the sequence numbers of the branch's event log to merge; every event by default.
  """
  @spec merge(Branch.t(), keyword()) :: {:ok, Branch.t()} | {:error, term()}
  defdelegate merge(branch, opts \\ []), to: Cratis.Chronicle.Branches

  @doc """
  Merges a rehearsal of the tenant `ctx` works in into production, which deletes the rehearsal. Only a rehearsal
  declared with `chronicle: [allow_merge: true]` can be merged; its next use starts it again, fresh and empty, and
  registers it again with its merge setting.

  Options: `:events` - the sequence numbers of the rehearsal's event log to merge; every event by default.
  """
  @spec merge_rehearsal(Context.t(), String.t(), keyword()) :: :ok | {:error, term()}
  def merge_rehearsal(%Context{} = ctx, rehearsal, opts \\ []) when is_binary(rehearsal) do
    events = Keyword.take(opts, [:events])

    with :ok <- Cratis.Chronicle.Branches.merge_rehearsal(rehearsal, events ++ production(ctx)) do
      ChronicleRehearsals.forget(ctx, rehearsal)
    end
  end

  @doc """
  The context of work in `branch`, entered from `ctx`, see the module documentation. The branch must belong to the
  tenant `ctx` works in. Entering the branch `ctx` already runs in returns `ctx`; work in a branch cannot enter
  another one. Raises `ArgumentError` otherwise.
  """
  @spec enter(Context.t(), Branch.t()) :: Context.t()
  def enter(%Context{branch: %Branch{} = current} = ctx, %Branch{} = branch) do
    if current.namespace == branch.namespace,
      do: ctx,
      else:
        raise(
          ArgumentError,
          "Work running in the branch '#{current.name}' (#{current.namespace}) cannot enter the branch " <>
            "'#{branch.name}' (#{branch.namespace})."
        )
  end

  def enter(%Context{} = ctx, %Branch{} = branch) do
    chronicle = ctx.chronicle || []
    production = ChronicleRehearsals.production_namespace(chronicle)

    unless branch.parent_namespace == production and
             ChronicleRehearsals.production_of(branch.namespace) == production do
      raise ArgumentError,
            "The branch '#{branch.name}' belongs to '#{branch.parent_namespace}', not to '#{production}' the work " <>
              "runs in."
    end

    %{
      ctx
      | branch: branch,
        rehearsal: rehearsal_of(ctx, branch),
        chronicle: Keyword.put(chronicle, :namespace, branch.namespace)
    }
  end

  # A branch runs in its origin: the rehearsal it was started from, or production. The context's own rehearsal is
  # kept, with its overrides, when it is that origin.
  defp rehearsal_of(ctx, branch) do
    current = Rehearsals.current(ctx)
    origin = rehearsal(branch)

    cond do
      origin == nil and current.rehearsal == nil -> current
      origin == nil -> Rehearsals.Context.production()
      current.rehearsal && Rehearsal.matches?(current.rehearsal, origin) -> current
      true -> Rehearsals.running_as(ctx.application, origin)
    end
  end

  @doc "The branch a context runs in, or `nil`."
  @spec current(Context.t()) :: Branch.t() | nil
  def current(%Context{branch: branch}), do: branch

  @doc "Whether a context runs in a branch."
  @spec in_branch?(Context.t()) :: boolean()
  def in_branch?(%Context{branch: %Branch{}}), do: true

  def in_branch?(%Context{chronicle: chronicle}),
    do: Cratis.Chronicle.Branches.branch_namespace?(Keyword.get(chronicle || [], :namespace))

  @doc "The physical (lowercase) name of the rehearsal a branch was started from, or `nil` for production."
  @spec rehearsal(Branch.t()) :: String.t() | nil
  def rehearsal(%Branch{origin: origin}) do
    if origin in [nil, ""] or String.downcase(origin) == String.downcase(@main),
      do: nil,
      else: String.downcase(origin)
  end

  @doc """
  The suffix Chronicle names the collections, tables and namespace of a branch with: the first 10 characters of
  the lowercase base32 of the SHA-256 of its id. It is the suffix of Arc for .NET (`ReadModelOverlay`).
  """
  @spec suffix(Branch.t() | String.t()) :: String.t()
  def suffix(%Branch{id: id}), do: suffix(id)

  def suffix(id) when is_binary(id) do
    <<bits::bitstring-size(@suffix_length * 5), _rest::bitstring>> = :crypto.hash(:sha256, id)
    for <<value::5 <- bits>>, into: "", do: <<Enum.at(@alphabet, value)>>
  end

  @doc """
  The branch an event was appended in, for a reactor handling it: `nil` for an event of production or a
  rehearsal. The kernel reports the branch's name and id with the event; its lease and fork point are read from
  the catalog. When the kernel does not report them, the branch is found in the catalog by its namespace.
  """
  @spec of_event(keyword() | nil, map()) :: Branch.t() | nil
  def of_event(chronicle, %{namespace: namespace} = event_context) when is_binary(namespace) do
    if Cratis.Chronicle.Branches.branch_namespace?(namespace) do
      opts = [
        client: Keyword.get(chronicle || [], :client, @default_client),
        namespace: ChronicleRehearsals.production_of(namespace)
      ]

      reported(Map.get(event_context, :branch), opts) || in_catalog(namespace, opts) ||
        unknown(namespace, opts)
    end
  end

  def of_event(_chronicle, _event_context), do: nil

  defp reported({name, id}, opts) when is_binary(name) and name != "" and is_binary(id) do
    case Cratis.Chronicle.Branches.get(name, id, opts) do
      {:ok, %Branch{} = branch} -> branch
      _none -> nil
    end
  rescue
    _failure -> nil
  catch
    :exit, _reason -> nil
  end

  defp reported(_branch, _opts), do: nil

  # The kernel lists a branch with the namespace it addresses it as.
  defp in_catalog(namespace, opts) do
    case all(opts) do
      {:ok, branches} -> Enum.find(branches, &(&1.namespace == namespace))
      _error -> nil
    end
  rescue
    _failure -> nil
  catch
    :exit, _reason -> nil
  end

  defp all(opts) do
    client = Keyword.fetch!(opts, :client)
    namespace = Keyword.fetch!(opts, :namespace)

    with %{} = config <- Cratis.Chronicle.Client.config(client),
         {:ok, channel} <- Connection.channel(config.connection),
         {:ok, envelope} <-
           Branches.Stub.all_branches(
             channel,
             struct(AllBranchesRequest, EventStore: config.event_store, Namespace: namespace)
           ),
         {:ok, branches} <- WireResult.unwrap(envelope) do
      {:ok,
       (branches || [])
       |> Enum.filter(&Branch.branch?/1)
       |> Enum.map(&Branch.from_wire(&1, client, namespace))}
    else
      nil -> {:error, :no_client}
      error -> error
    end
  end

  # What the namespace tells when Chronicle cannot be asked: the origin and the namespace, without the lease or
  # the fork point. Appends still go to the branch; reads of a branch of production see production as it is.
  defp unknown(namespace, opts) do
    [_production, origin, _suffix] = String.split(namespace, @separator)

    Logger.warning(
      "The branch '#{namespace}' an event was appended in is not in Chronicle's catalog; the work runs in it " <>
        "without its fork point"
    )

    %Branch{
      origin: if(origin == String.downcase(@main), do: @main, else: origin),
      fork_point: nil,
      namespace: namespace,
      client: Keyword.fetch!(opts, :client),
      parent_namespace: Keyword.fetch!(opts, :namespace)
    }
  end

  defp production(%Context{chronicle: chronicle}) do
    chronicle = chronicle || []

    [
      client: Keyword.get(chronicle, :client, @default_client),
      namespace: ChronicleRehearsals.production_namespace(chronicle)
    ]
  end

  defp namespace(%Context{branch: %Branch{namespace: namespace}}), do: namespace
  defp namespace(%Context{chronicle: chronicle}), do: Keyword.get(chronicle || [], :namespace)
end
