# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.Audit.Telemetry do
  @moduledoc """
  The attribute names audit and switching use on spans, and the request tagging every admitted request gets.

  | Attribute | Value |
  | --- | --- |
  | `cratis.tenant` | The tenant of the request, when there is one |
  | `cratis.rehearsal` | The rehearsal of the request; absent for production |
  | `cratis.selection.elevated` | `true` when the request runs in a rehearsal or with availability overrides |

  The `cratis.audit` span event of an audited action carries `cratis.audit.action`, `cratis.tenant`,
  `cratis.rehearsal` and, for a refusal, `cratis.audit.refusal`.

  The attributes are set on the current OpenTelemetry span when the application has `opentelemetry_api`, and
  are also in the metadata of the telemetry event `[:cratis, :arc, :request, :admitted]`.
  """

  @tenant "cratis.tenant"
  @rehearsal "cratis.rehearsal"
  @elevated "cratis.selection.elevated"
  @action "cratis.audit.action"
  @refusal "cratis.audit.refusal"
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
  def refusal, do: @refusal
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
