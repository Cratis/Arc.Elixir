# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.Audit.Chronicle do
  @moduledoc """
  An audit that keeps the audit trail in Chronicle: it records each action with `Cratis.Arc.Audit.Logging` and
  appends it as an event to the event log of the tenant's production namespace, through the Chronicle options of
  the application (`chronicle:`). The audit trail stays in production whatever rehearsal the request runs in.

      config :my_app, MyApp.Arc, audit: Cratis.Arc.Audit.Chronicle

  The event source is the subject of the record, the caller's id, or `"anonymous"`. The events are those of Arc
  for .NET, in `Cratis.Arc.Audit.Events`:

  | Action | Event |
  | --- | --- |
  | `:rehearsal_selection_confirmed` | `RehearsalSelectionConfirmed` |
  | `:rehearsal_selection_refused` | `RehearsalSelectionRefused`, with the refusal |
  | `:rehearsal_revalidation_refused` | `RehearsalRevalidationRefused`, with the refusal |
  | `:tenant_selection_confirmed`, `:tenant_selection_refused`, `:tenant_revalidation_refused` | `TenantSelectionConfirmed`, `TenantSelectionRefused`, `TenantRevalidationRefused` |
  | `:non_default_context_accepted` | `NonDefaultContextAccepted` |
  | `:availability_overrides_used` | `AvailabilityOverridesUsed` |

  Each carries `tenant`, `rehearsal` and `detail`, empty when the record has none. The Chronicle client registers
  them like your own event types when it discovers loaded modules; with `discover: false` or `otp_app:`, add
  `Cratis.Arc.Audit.Chronicle.event_types/0` to its `event_types:`.

  To keep another audit as well, write your own module that calls it and `append/1`.
  """

  @behaviour Cratis.Arc.Audit

  require Logger

  alias Cratis.Arc.Audit.{Events, Logging, Record}

  @anonymous "anonymous"

  @events %{
    rehearsal_selection_confirmed: Events.RehearsalSelectionConfirmed,
    rehearsal_selection_refused: Events.RehearsalSelectionRefused,
    rehearsal_revalidation_refused: Events.RehearsalRevalidationRefused,
    tenant_selection_confirmed: Events.TenantSelectionConfirmed,
    tenant_selection_refused: Events.TenantSelectionRefused,
    tenant_revalidation_refused: Events.TenantRevalidationRefused,
    non_default_context_accepted: Events.NonDefaultContextAccepted,
    availability_overrides_used: Events.AvailabilityOverridesUsed
  }

  @doc "The event types this audit appends."
  @spec event_types() :: [module()]
  def event_types, do: @events |> Map.values() |> Enum.sort()

  @impl true
  def record(%Record{} = record) do
    Logging.record(record)
    append(record)
  end

  @doc """
  Appends a record to Chronicle, to the event log of its tenant's production namespace. A failure is logged and
  never raised.
  """
  @spec append(Record.t()) :: :ok
  def append(%Record{application: app} = record) do
    case Cratis.Chronicle.append(
           record.subject || @anonymous,
           to_event(record),
           options(app, record)
         ) do
      :ok ->
        :ok

      {:error, reason} ->
        failed(record, inspect(reason))
    end
  rescue
    exception -> failed(record, Exception.message(exception))
  catch
    :exit, reason -> failed(record, inspect(reason))
  end

  defp failed(record, reason) do
    Logger.error(
      "The audited action #{Cratis.Arc.Audit.event_name(record.action)} could not be appended to Chronicle: #{reason}",
      category: :audit
    )

    :ok
  end

  @doc "The event of a record."
  @spec to_event(Record.t()) :: struct()
  def to_event(%Record{} = record) do
    fields = %{
      tenant: record.tenant || "",
      rehearsal: record.rehearsal || "",
      detail: record.detail || "",
      refusal: record.refusal || ""
    }

    module = Map.fetch!(@events, record.action)
    struct(module, Map.take(fields, Map.keys(module.__struct__())))
  end

  # Production's namespace of the tenant: the audit trail never goes to a rehearsal.
  defp options(nil, _record), do: []

  defp options(app, record) do
    chronicle = Cratis.Arc.Application.state(app).config[:chronicle] || []
    Cratis.Arc.Tenancy.chronicle_options(chronicle, record.tenant)
  end
end
