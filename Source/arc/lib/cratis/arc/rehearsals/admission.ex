# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.Rehearsals.Admission do
  @moduledoc false

  # Admits a request into what it asked to run in: resolves the rehearsal, checks the caller's expectation,
  # decodes the overrides against the application's manifest, tags the request and audits non-default contexts.

  require Logger

  alias Cratis.Arc.{Audit, Rehearsals}
  alias Cratis.Arc.Availability.Overrides
  alias Cratis.Arc.Rehearsals.{Context, Resolver}

  @spec admit(Plug.Conn.t(), module(), Cratis.Arc.Principal.t(), String.t() | nil, term()) ::
          {:ok, Context.t()} | {:refused, Resolver.refusal()} | {:mismatch, String.t()}
  def admit(conn, app, principal, tenant, proof) do
    case Resolver.resolve(app, conn.req_headers, principal, proof, tenant) do
      {:ok, context, dropped?} ->
        with :ok <- check_expectation(conn, context) do
          if dropped?,
            do:
              Logger.info(
                "A request to '#{conn.request_path}' sent availability overrides it may not apply; they were dropped"
              )

          context = decode(app, context)
          admitted(app, context, principal, tenant)
          {:ok, context}
        end

      {:refused, refusal, requested} ->
        Logger.warning(
          "A request to '#{conn.request_path}' asked for the rehearsal #{inspect(requested)} and was refused: #{refusal}"
        )

        refused(app, principal, tenant, requested, refusal)
        {:refused, refusal}
    end
  end

  defp check_expectation(conn, context) do
    effective = Context.name(context) || "production"

    case Plug.Conn.get_req_header(conn, Rehearsals.expected_rehearsal_header()) do
      [] ->
        :ok

      [expected] ->
        if String.downcase(String.trim(expected)) == String.downcase(effective),
          do: :ok,
          else: {:mismatch, effective}

      _repeated ->
        {:mismatch, effective}
    end
  end

  # An anonymous caller, or a header that cannot name a rehearsal, could otherwise write arbitrary entries into the
  # audit trail.
  defp refused(_app, _principal, _tenant, _requested, :malformed), do: :ok
  defp refused(_app, %{authenticated?: false}, _tenant, _requested, _refusal), do: :ok

  defp refused(app, principal, tenant, requested, refusal) do
    Audit.record(app, %Audit.Record{
      action: :rehearsal_selection_refused,
      subject: principal.id,
      tenant: tenant,
      rehearsal: if(Cratis.Arc.Rehearsals.valid_name?(requested), do: requested),
      refusal: Cratis.Arc.Rehearsals.refusal_to_wire(refusal)
    })
  end

  # The overrides as far as the caller may apply them. They never fail the request.
  defp decode(_app, %Context{overrides: nil} = context), do: context

  defp decode(app, %Context{} = context) do
    case Cratis.Arc.Application.state(app)[:availability] do
      %{overrides_manifest: manifest} ->
        case Overrides.decode(context.overrides, manifest) do
          {:ok, overrides} ->
            %{context | availability: Overrides.permitted_by(overrides, context.permission)}

          {:error, failure} ->
            Logger.info(
              "The availability overrides of a request could not be applied and were dropped: #{failure}"
            )

            context
        end

      _no_availability ->
        context
    end
  end

  defp admitted(app, context, principal, tenant) do
    name = Context.name(context)
    non_default? = Context.non_default?(context)
    Audit.Telemetry.tag(tenant, name, non_default?)

    if non_default? do
      subject = if principal.authenticated?, do: principal.id

      if context.rehearsal != nil and context.trust in [:development, :policy] do
        Audit.record(app, %Audit.Record{
          action: :non_default_context_accepted,
          subject: subject,
          tenant: tenant,
          rehearsal: name,
          detail: trust_name(context.trust)
        })
      end

      if context.overrides != nil and context.permission != :none do
        Audit.record(app, %Audit.Record{
          action: :availability_overrides_used,
          subject: subject,
          tenant: tenant,
          rehearsal: name,
          detail: Overrides.permission_to_wire(context.permission)
        })
      end
    end

    :ok
  end

  defp trust_name(:development), do: "Development"
  defp trust_name(:policy), do: "Policy"
end
