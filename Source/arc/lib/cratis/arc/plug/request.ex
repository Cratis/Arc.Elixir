# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.Plug.Request do
  @moduledoc false

  # Builds the Arc context for an HTTP request or a WebSocket handshake: correlation, tenant,
  # severity tolerance, the authenticated principal and the rehearsal it runs in. A request asking for a
  # rehearsal it may not use is answered `403`; a request expecting a different rehearsal is answered `409`.
  # Both come back as `{:refused, conn}`, halted.

  import Plug.Conn

  alias Cratis.Arc.{Authentication, Context, Localization, Principal}
  alias Cratis.Arc.Plug.Localization, as: RequestLocalization
  alias Cratis.Arc.Rehearsals.{Admission, Proof}

  @uuid ~r/\A[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\z/
  @max_allowed_severity 2

  @spec build(Plug.Conn.t(), module()) ::
          {:ok, Plug.Conn.t(), Context.t()}
          | {:unauthenticated, Plug.Conn.t()}
          | {:refused, Plug.Conn.t()}
  def build(conn, app, identified? \\ fn _principal -> true end) do
    %{config: config, localization: localization} = Cratis.Arc.Application.state(app)
    conn = RequestLocalization.prepare(conn, localization)
    correlation = correlation_id(conn, config[:correlation_header])
    conn = put_resp_header(conn, config[:correlation_header], correlation)

    conn = Plug.Conn.put_private(conn, :arc_application, app)

    Proof.clear()
    auth = Authentication.authenticate(conn, config)
    proof = Proof.take()

    case auth do
      :failed ->
        {:unauthenticated, conn}

      auth ->
        principal =
          case auth do
            {:authenticated, %Principal{} = p} -> p
            :anonymous -> Principal.anonymous()
          end

        # The caller is judged on the principal alone, before the tenant (which may decode the query
        # string) or anything else of the request is read.
        if identified?.(principal) do
          admit(conn, app, config, principal, proof, correlation)
        else
          {:unidentified, conn, correlation}
        end
    end
  end

  defp admit(conn, app, config, principal, proof, correlation) do
    tenant = Cratis.Arc.Tenancy.resolve(conn, principal, config)

    case Admission.admit(conn, app, principal, tenant, proof) do
      {:ok, rehearsal} ->
        ctx =
          Cratis.Arc.context(app,
            principal: principal,
            ui_language: Localization.ui_language(conn),
            tenant: tenant,
            rehearsal: rehearsal,
            correlation_id: correlation,
            allowed_severity: allowed_severity(conn)
          )

        {:ok, conn, ctx}

      {:refused, refusal} ->
        # The refusal tells the caller whom to ask: the operator (`not-available`) or the
        # application owner (`forbidden`).
        refused(conn, 403, %{"refusal" => Cratis.Arc.Rehearsals.refusal_to_wire(refusal)})

      {:mismatch, effective} ->
        refused(conn, 409, %{"refusal" => "rehearsal-mismatch", "effective" => effective})
    end
  end

  defp refused(conn, status, body) do
    conn =
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(status, Jason.encode!(body))
      |> halt()

    {:refused, conn}
  end

  defp correlation_id(conn, header) do
    case first_header(conn, header) do
      nil ->
        Context.new_correlation_id()

      value ->
        if Regex.match?(@uuid, value),
          do: String.downcase(value),
          else: Context.new_correlation_id()
    end
  end

  defp allowed_severity(conn) do
    with value when is_binary(value) <- first_header(conn, "x-allowed-severity"),
         {n, ""} <- Integer.parse(value),
         true <- n in 0..3 do
      min(n, @max_allowed_severity)
    else
      _ -> -1
    end
  end

  defp first_header(conn, name) do
    case get_req_header(conn, name) do
      [value | _] -> value
      [] -> nil
    end
  end
end
