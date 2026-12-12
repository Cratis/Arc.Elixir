# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.Audit do
  @moduledoc """
  Switching what a request runs in is audited. Arc records each action through the audit module of the
  application, `audit: MyApp.Audit` (a module implementing this behaviour), by default
  `Cratis.Arc.Audit.Logging`: a structured log entry and telemetry.

  | Action | Event id | When |
  | --- | --- | --- |
  | `:rehearsal_selection_confirmed` | 9100 | AuthProxy confirms a selection with `purpose=select` and the caller may select the rehearsal |
  | `:rehearsal_selection_refused` | 9101 | AuthProxy confirms a selection with `purpose=select` and the caller may not |
  | `:rehearsal_revalidation_refused` | 9102 | AuthProxy revalidates an earlier selection with `purpose=revalidate` and it no longer holds |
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
    module(app).record(record)
    :ok
  rescue
    exception ->
      Logger.error(
        "The audited action #{event_name(record.action)} could not be recorded: #{Exception.message(exception)}",
        category: :audit
      )

      :ok
  end
end

defmodule Cratis.Arc.Audit.Record do
  @moduledoc """
  An audited action: who (`subject`, the caller's id), in which tenant and rehearsal, and a `detail`, such as
  the override permission or why a rehearsal was trusted.
  """

  defstruct [:action, :subject, :tenant, :rehearsal, :detail]

  @type t :: %__MODULE__{
          action: Cratis.Arc.Audit.action(),
          subject: String.t() | nil,
          tenant: String.t() | nil,
          rehearsal: String.t() | nil,
          detail: String.t() | nil
        }
end

defmodule Cratis.Arc.Audit.Logging do
  @moduledoc """
  The default audit: each action is an information log entry with the metadata `category: :audit`,
  `event_id` (the stable id of the action) and `event_name`, the telemetry event `[:cratis, :arc, :audit]` and,
  when the application has OpenTelemetry, a `cratis.audit` event on the current span.

  Route the entries with `category: :audit` to where your audit trail lives. To keep this default with your own
  audit module, call `Cratis.Arc.Audit.Logging.record/1` from it.
  """

  @behaviour Cratis.Arc.Audit

  require Logger

  alias Cratis.Arc.Audit
  alias Cratis.Arc.Audit.Telemetry

  @impl true
  def record(%Audit.Record{} = record) do
    name = Audit.event_name(record.action)

    Logger.info(
      "Audit #{name}: subject '#{record.subject}', tenant '#{record.tenant}', rehearsal '#{record.rehearsal}', #{record.detail}",
      category: :audit,
      event_id: Audit.event_id(record.action),
      event_name: name,
      audit_subject: record.subject,
      audit_tenant: record.tenant,
      audit_rehearsal: record.rehearsal,
      audit_detail: record.detail
    )

    :telemetry.execute([:cratis, :arc, :audit], %{count: 1}, %{
      action: record.action,
      event_id: Audit.event_id(record.action),
      record: record
    })

    Telemetry.add_span_event(Telemetry.span_event(), %{
      Telemetry.action() => name,
      Telemetry.tenant() => record.tenant,
      Telemetry.rehearsal() => record.rehearsal
    })

    :ok
  end
end

defmodule Cratis.Arc.Audit.Telemetry do
  @moduledoc """
  The attribute names audit and switching use on spans, and the request tagging every admitted request gets.

  | Attribute | Value |
  | --- | --- |
  | `cratis.tenant` | The tenant of the request, when there is one |
  | `cratis.rehearsal` | The rehearsal of the request; absent for production |
  | `cratis.selection.elevated` | `true` when the request runs in a rehearsal or with availability overrides |

  The attributes are set on the current OpenTelemetry span when the application has `opentelemetry_api`, and
  are also in the metadata of the telemetry event `[:cratis, :arc, :request, :admitted]`.
  """

  @tenant "cratis.tenant"
  @rehearsal "cratis.rehearsal"
  @elevated "cratis.selection.elevated"
  @action "cratis.audit.action"
  @span_event "cratis.audit"

  @doc false
  def tenant, do: @tenant
  @doc false
  def rehearsal, do: @rehearsal
  @doc false
  def elevated, do: @elevated
  @doc false
  def action, do: @action
  @doc false
  def span_event, do: @span_event

  @doc "Tags the current request with its tenant, its rehearsal and whether the selection is elevated."
  @spec tag(String.t() | nil, String.t() | nil, boolean()) :: :ok
  def tag(tenant, rehearsal, elevated?) do
    :telemetry.execute([:cratis, :arc, :request, :admitted], %{count: 1}, %{
      tenant: tenant,
      rehearsal: rehearsal,
      elevated?: elevated?
    })

    attributes =
      %{@rehearsal => rehearsal, @elevated => elevated?}
      |> then(&if(tenant in [nil, ""], do: &1, else: Map.put(&1, @tenant, tenant)))

    set_span_attributes(attributes)
  end

  # OpenTelemetry is optional: the API is called only when the application has it, and without an SDK every
  # call is a no-op.
  @doc false
  def set_span_attributes(attributes) do
    with true <- open_telemetry?() do
      apply(:otel_span, :set_attributes, [current_span(), compact(attributes)])
    end

    :ok
  end

  @doc false
  def add_span_event(name, attributes) do
    with true <- open_telemetry?() do
      apply(:otel_span, :add_event, [current_span(), name, compact(attributes)])
    end

    :ok
  end

  defp open_telemetry?, do: Code.ensure_loaded?(:otel_span) and Code.ensure_loaded?(:otel_tracer)

  defp current_span, do: apply(:otel_tracer, :current_span_ctx, [])

  defp compact(attributes), do: Map.reject(attributes, fn {_key, value} -> value == nil end)
end
