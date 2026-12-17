# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.Subscription do
  @moduledoc """
  One live subscription to an observable query.

  A subscription is a process under the application's dynamic supervisor. It runs the query,
  sends the owner `{:arc_query_result, id, %Cratis.Arc.QueryResult{}}`, and sends another every time a
  watched read model changes or a topic is notified. It monitors the owner and ends with it.

  By default every message is the whole result. With `transfer: :changes` in the spec the first message
  is the whole result (or, with `previous:` in the spec, only what differs from those items) and each later one is `{:arc_query_changes, id, %Cratis.Arc.ChangeSet{}}`, what
  was added, replaced and removed since the last one, and nothing is sent when nothing changed. The
  subscription keeps the last result to compare with. The whole result is sent again when it cannot be
  described as changes: the query failed, its items have no identity, or it asks for a sort or a page
  (`Cratis.Arc.ChangeSet.ordered?/1`). Spec `:key` names the identity member. This knows nothing of
  where the data comes from: any source that triggers a re-run works the same.

  It uses `restart: :temporary`: a failing subscription ends instead of restarting and failing
  again in a loop; the client resubscribes.
  """

  use GenServer, restart: :temporary

  require Logger

  alias Cratis.Arc.{ChangeSet, Notifier, Pipeline, QueryResult}

  @debounce_ms 25

  @doc """
  Starts a subscription. `spec` is a map with `:owner`, `:id`, `:descriptor`, `:query`, `:args`,
  `:ctx` and `:opts`. Requires the application to be started.
  """
  @spec start(module(), map()) :: {:ok, pid()} | {:error, term()}
  def start(app, spec) do
    DynamicSupervisor.start_child(
      Notifier.subscriptions(app),
      {__MODULE__, Map.put(spec, :app, app)}
    )
  end

  @doc "Stops a subscription."
  @spec stop(pid()) :: :ok
  def stop(pid) do
    GenServer.cast(pid, :stop)
  end

  @doc false
  def start_link(spec), do: GenServer.start_link(__MODULE__, spec)

  @impl true
  def init(spec) do
    Process.monitor(spec.owner)

    state =
      Map.merge(
        %{transfer: :snapshot, key: nil},
        Map.merge(%{previous: nil}, spec) |> Map.merge(%{pending?: false, watchers: []})
      )

    {:ok, state, {:continue, :subscribe}}
  end

  @impl true
  def handle_continue(:subscribe, state) do
    watchers =
      for target <- state.query.watch, reduce: [] do
        acc ->
          case watch(target, state) do
            {:ok, watcher} ->
              [watcher | acc]

            {:error, reason} ->
              Logger.warning("Arc could not watch #{inspect(target)}: #{inspect(reason)}")
              acc
          end
      end

    for topic <- state.query.topics,
        do: Registry.register(Notifier.registry(state.app), topic, nil)

    state = send_result(state)
    {:noreply, %{state | watchers: watchers}}
  end

  # A Chronicle read model module, or `{watch_module, target}` for a source that implements
  # `Cratis.Arc.Watch`, for example `ArcMongo.watch/1`.
  defp watch({module, target}, state) when is_atom(module) do
    case module.subscribe(target, state.ctx, self()) do
      {:ok, handle} -> {:ok, {:custom, module, handle}}
      other -> other
    end
  end

  defp watch(model, state) when is_atom(model) do
    chronicle = Keyword.take(state.ctx.chronicle, [:client, :namespace])

    case Cratis.Chronicle.ReadModels.subscribe(model, chronicle) do
      {:ok, watcher} -> {:ok, {:chronicle, watcher}}
      other -> other
    end
  end

  @impl true
  def handle_info({:chronicle_read_model_changed, _model, _changeset}, state),
    do: {:noreply, schedule(state)}

  def handle_info({:arc_notify, _topic}, state), do: {:noreply, schedule(state)}

  def handle_info(:rerun, state) do
    state = send_result(state)
    {:noreply, %{state | pending?: false}}
  end

  def handle_info({:DOWN, _ref, :process, owner, _reason}, %{owner: owner} = state),
    do: {:stop, :normal, state}

  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def handle_cast(:stop, state), do: {:stop, :normal, state}

  @impl true
  def terminate(_reason, state) do
    for watcher <- state.watchers do
      case watcher do
        {:chronicle, handle} -> Cratis.Chronicle.ReadModels.unsubscribe(handle)
        {:custom, module, handle} -> module.unsubscribe(handle)
      end
    end

    :ok
  end

  defp schedule(%{pending?: true} = state), do: state

  defp schedule(state) do
    Process.send_after(self(), :rerun, @debounce_ms)
    %{state | pending?: true}
  end

  defp send_result(state) do
    result =
      Pipeline.execute_query(state.descriptor, state.query, state.args, state.ctx, state.opts)

    deliver(result, state)
  end

  defp deliver(result, %{transfer: :snapshot} = state) do
    send(state.owner, {:arc_query_result, state.id, result})
    state
  end

  defp deliver(%QueryResult{data: items} = result, %{transfer: :changes} = state)
       when is_list(items) do
    if QueryResult.success?(result),
      do: deliver_changes(result, items, state),
      else: snapshot(result, state)
  end

  defp deliver(result, state), do: snapshot(result, state)

  defp deliver_changes(result, items, state) do
    change_set = ChangeSet.diff(state.previous, items, key: state.key)

    cond do
      state.previous == nil or ChangeSet.ordered?(state.opts) or not change_set.identity? ->
        snapshot(result, state)

      ChangeSet.empty?(change_set) ->
        state

      true ->
        send(state.owner, {:arc_query_changes, state.id, change_set})
        %{state | previous: items}
    end
  end

  # The whole result, which the owner shows instead of what it had. `previous` is what the owner now has.
  defp snapshot(%QueryResult{data: items} = result, state) do
    send(state.owner, {:arc_query_result, state.id, result})
    %{state | previous: if(is_list(items) and QueryResult.success?(result), do: items)}
  end
end
