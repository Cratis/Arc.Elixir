# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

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
      "Audit #{name}: subject '#{record.subject}', tenant '#{record.tenant}', rehearsal '#{record.rehearsal}', refusal '#{record.refusal}', #{record.detail}",
      category: :audit,
      event_id: Audit.event_id(record.action),
      event_name: name,
      audit_subject: record.subject,
      audit_tenant: record.tenant,
      audit_rehearsal: record.rehearsal,
      audit_refusal: record.refusal,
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
      Telemetry.rehearsal() => record.rehearsal,
      Telemetry.refusal() => record.refusal
    })

    :ok
  end
end
