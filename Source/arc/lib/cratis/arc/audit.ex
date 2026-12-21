# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.Audit do
  @moduledoc """
  Switching what a request runs in is audited. Arc records each action through the audit module of the
  application, `audit: MyApp.Audit` (a module implementing this behaviour), by default
  `Cratis.Arc.Audit.Logging`: a structured log entry and telemetry. `Cratis.Arc.Audit.Chronicle` also appends each
  action to Chronicle.

  | Action | Event id | When |
  | --- | --- | --- |
  | `:rehearsal_selection_confirmed` | 9100 | AuthProxy confirms a selection with `purpose=select` and the caller may select the rehearsal |
  | `:rehearsal_selection_refused` | 9101 | AuthProxy confirms a selection with `purpose=select` and the caller may not, or a request of an authenticated caller asks for a rehearsal it may not use |
  | `:rehearsal_revalidation_refused` | 9102 | AuthProxy revalidates an earlier selection with `purpose=revalidate` and it no longer holds |

  A refused selection or revalidation carries why in `refusal`: `not-available`, `forbidden`,
  `not-permitted`, `switching-not-allowed`, `undeclared` or `not-proven`.
  | `:tenant_selection_confirmed`, `:tenant_selection_refused`, `:tenant_revalidation_refused` | 9103–9105 | Recorded by a host that confirms tenant selections |
  | `:non_default_context_accepted` | 9106 | A host reached directly, in development or through the switching policy, runs a request in a rehearsal |
  | `:availability_overrides_used` | 9107 | A request carries availability overrides the caller may apply |

  Revalidations that still hold are not audited, so only real changes appear. A failure to record is logged
  and never fails the request.
  """

  require Logger

  alias Cratis.Arc.Audit.Record

  @callback record(Record.t()) :: :ok

  @actions [
    rehearsal_selection_confirmed: {9100, "RehearsalSelectionConfirmed"},
    rehearsal_selection_refused: {9101, "RehearsalSelectionRefused"},
    rehearsal_revalidation_refused: {9102, "RehearsalRevalidationRefused"},
    tenant_selection_confirmed: {9103, "TenantSelectionConfirmed"},
    tenant_selection_refused: {9104, "TenantSelectionRefused"},
    tenant_revalidation_refused: {9105, "TenantRevalidationRefused"},
    non_default_context_accepted: {9106, "NonDefaultContextAccepted"},
    availability_overrides_used: {9107, "AvailabilityOverridesUsed"}
  ]

  @typedoc "An audited action."
  @type action ::
          :rehearsal_selection_confirmed
          | :rehearsal_selection_refused
          | :rehearsal_revalidation_refused
          | :tenant_selection_confirmed
          | :tenant_selection_refused
          | :tenant_revalidation_refused
          | :non_default_context_accepted
          | :availability_overrides_used

  @doc "The audited actions."
  @spec actions() :: [action()]
  def actions, do: Keyword.keys(@actions)

  @doc "The stable event id of an action, shared with every Arc implementation."
  @spec event_id(action()) :: pos_integer()
  def event_id(action), do: @actions |> Keyword.fetch!(action) |> elem(0)

  @doc "The name of an action, as Arc on .NET names it (`RehearsalSelectionConfirmed`)."
  @spec event_name(action()) :: String.t()
  def event_name(action), do: @actions |> Keyword.fetch!(action) |> elem(1)

  @doc "The audit module of an application."
  @spec module(module()) :: module()
  def module(app),
    do: Keyword.get(Cratis.Arc.Application.state(app).config, :audit) || Cratis.Arc.Audit.Logging

  @doc "Records an action through the application's audit module. A failure is logged, never raised."
  @spec record(module(), Record.t()) :: :ok
  def record(app, %Record{} = record) do
    module(app).record(%{record | application: app})
    :ok
  rescue
    exception -> not_recorded(record, Exception.message(exception))
  catch
    :exit, reason -> not_recorded(record, inspect(reason))
  end

  defp not_recorded(record, reason) do
    Logger.error(
      "The audited action #{event_name(record.action)} could not be recorded: #{reason}",
      category: :audit
    )

    :ok
  end
end
