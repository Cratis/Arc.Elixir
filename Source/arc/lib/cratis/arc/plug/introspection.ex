# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.Plug.Introspection do
  @moduledoc false

  # The `/.cratis/*` discovery, identity and hub routes.

  import Plug.Conn

  alias Cratis.Arc.Descriptor
  alias Cratis.Arc.Plug.{Localization, Request, SseHub}
  alias Cratis.Arc.Plug.SseHub.InitialSubscription

  def call(conn, app, state) do
    case {conn.method, conn.request_path} do
      {"GET", "/.cratis/commands"} ->
        catalog(conn, app, state, build: &commands/2)

      {"GET", "/.cratis/queries"} ->
        catalog(conn, app, state, build: &queries/2)

      {"GET", "/.cratis/structure"} ->
        catalog(conn, app, state, build: &structure/2)

      {"GET", "/.cratis/authorization"} ->
        catalog(conn, app, state, build: &authorization/2)

      {"GET", "/.cratis/availability/model"} ->
        if Cratis.Arc.Availability.enabled?(app),
          do: catalog(conn, app, state, build_in: &availability_model/3, per_user: true),
          else: conn

      {"GET", "/.cratis/rehearsals"} ->
        catalog(conn, app, state, build_in: &rehearsals/3, per_user: true)

      {"GET", "/.cratis/rehearsals/selectable"} ->
        if Cratis.Arc.Switching.offered?(app), do: selectable(conn, app), else: conn

      {"GET", "/.cratis/me"} ->
        identity(conn, app, state)

      {"GET", "/.cratis/identity-details/schema"} ->
        catalog(conn, app, state, build: &identity_schema/2)

      {"GET", "/.cratis/users"} ->
        catalog(conn, app, state, build: &users/2, per_user: true)

      {"GET", "/.cratis/tenants"} ->
        catalog(conn, app, state, build: &tenants/2, per_user: true)

      {"GET", "/.cratis/context"} ->
        catalog(conn, app, state, build: &context/2, per_user: true)

      {"GET", "/.cratis/queries/ws"} ->
        hub(conn, app)

      {"GET", "/.cratis/queries/sse"} ->
        sse_hub(conn, app, state.config)

      {"POST", "/.cratis/queries/sse/subscribe"} ->
        sse_control(conn, app, :subscribe)

      {"POST", "/.cratis/queries/sse/unsubscribe"} ->
        sse_control(conn, app, :unsubscribe)

      {"GET", "/.cratis/event-model" <> _ = path} ->
        Cratis.Arc.Plug.EventModel.call(conn, app, state, path)

      _ ->
        conn
    end
  end

  defp hub(conn, app) do
    case Request.build(conn, app) do
      {:ok, conn, ctx} ->
        Localization.upgrade(conn, Cratis.Arc.Plug.Hub, %{app: app, ctx: ctx})

      {:unauthenticated, conn} ->
        json(conn, 401, %{"message" => "Authentication failed."})

      {:refused, conn} ->
        conn
    end
  end

  defp sse_hub(conn, app, config) do
    case InitialSubscription.admit(conn, config) do
      {:ok, enabled?, encoded} -> open_sse_hub(conn, app, enabled?, encoded)
      {:error, status} -> send_status(conn, status)
    end
  end

  defp open_sse_hub(conn, app, enabled?, encoded) do
    case Request.build(conn, app) do
      {:ok, conn, ctx} ->
        case InitialSubscription.decode(encoded) do
          {:ok, subscription} ->
            conn |> SseHub.stream(app, ctx, {enabled?, subscription}) |> halt()

          {:error, status} ->
            send_status(conn, status)
        end

      {:unauthenticated, conn} ->
        json(conn, 401, %{"message" => "Authentication failed."})

      {:refused, conn} ->
        conn
    end
  end

  defp sse_control(conn, app, kind) do
    case Request.build(conn, app) do
      {:ok, conn, ctx} ->
        case Cratis.Arc.Plug.read_json(conn, app) do
          {:ok, conn, %{} = body} -> SseHub.control(conn, app, ctx, kind, body)
          {:ok, conn, _other} -> send_status(conn, 400)
          {:error, conn, _message} -> send_status(conn, 400)
        end

      {:unauthenticated, conn} ->
        json(conn, 401, %{"message" => "Authentication failed."})

      {:refused, conn} ->
        conn
    end
  end

  defp catalog(conn, app, state, opts) do
    case state.config[:introspection] do
      false -> conn
      _mode -> authenticated_catalog(conn, app, state, opts)
    end
  end

  defp authenticated_catalog(conn, app, state, opts) do
    case Request.build(conn, app) do
      {:unauthenticated, conn} ->
        json(conn, 401, %{"message" => "Authentication failed."})

      {:refused, conn} ->
        conn

      {:ok, conn, ctx} ->
        render_catalog(conn, ctx, state, opts)
    end
  end

  defp render_catalog(conn, ctx, state, opts) do
    if state.config[:introspection] == :authenticated and not ctx.principal.authenticated? do
      json(conn, 401, %{"message" => "Authentication is required."})
    else
      conn = if opts[:per_user], do: no_store(conn), else: conn

      body =
        case opts[:build_in] do
          nil -> opts[:build].(state, state.config)
          builder -> builder.(state, state.config, ctx)
        end

      json(conn, 200, body)
    end
  end

  defp commands(state, config) do
    opts = route_opts(config)

    for d <- state.commands do
      %{
        "name" => d.name,
        "namespace" => d.namespace |> Enum.drop(config[:segments_to_skip]) |> Enum.join("."),
        "route" => Descriptor.command_route(d, opts),
        "type" => inspect(d.module),
        "documentationSummary" => d.doc || "",
        "payloadSchema" => schema(d.fields)
      }
    end
  end

  defp queries(state, config) do
    opts = route_opts(config)

    for d <- state.read_models, q <- d.queries do
      %{
        "name" => Cratis.Arc.Naming.pascal(q.name),
        "namespace" => d.namespace |> Enum.drop(config[:segments_to_skip]) |> Enum.join("."),
        "route" => Descriptor.query_route(d, q, opts),
        "type" => inspect(d.module),
        "fullyQualifiedName" => Descriptor.query_name(d, q),
        "documentationSummary" => q.doc || "",
        "argumentsSchema" => schema(q.params)
      }
    end
  end

  defp authorization(state, _config), do: Cratis.Arc.AuthorizationManifest.build(state)

  defp structure(state, config),
    do:
      Cratis.Arc.Structure.build(
        state.commands,
        state.read_models,
        config[:segments_to_skip],
        config[:display_names] || :pascal_case
      )

  # What the application declares for availability, the entries overrides are encoded against, and the
  # overrides of the request as far as the caller may apply them.
  defp availability_model(state, _config, ctx) do
    definition = state.availability.definition
    manifest = state.availability.overrides_manifest

    %{
      "overrides" => Cratis.Arc.Availability.Overrides.to_wire(ctx.rehearsal.availability),
      "manifestVersion" => manifest.version,
      "entries" => manifest.entries,
      "audiences" =>
        for(
          a <- definition.audiences,
          do: %{"name" => a["name"], "description" => a["description"], "source" => ""}
        ),
      "blocks" =>
        for(
          b <- definition.blocks,
          do: %{
            "name" => b["name"],
            "description" => b["description"],
            "source" => "",
            "alternatives" => []
          }
        ),
      "gates" => [],
      "contextValues" =>
        for(
          v <- definition.values,
          do: %{
            "name" => v.name,
            "type" => "",
            "origin" => inspect(v.provider),
            "required" => v.required
          }
        ),
      "personas" => []
    }
  end

  # The declared rehearsals, their presets and whether the caller may select each.
  defp rehearsals(state, _config, ctx) do
    caller = Cratis.Arc.Switching.caller(ctx)

    for rehearsal <- state.rehearsals do
      access = Cratis.Arc.Switching.access_to(ctx.application, caller, rehearsal)

      Cratis.Arc.Rehearsals.Rehearsal.to_wire(
        rehearsal,
        Cratis.Arc.Rehearsals.access_to_wire(access)
      )
    end
  end

  # What AuthProxy confirms a selection with: the caller must be authenticated, `purpose` says whether this is a
  # selection now (`select`) or a check that an earlier one still holds (`revalidate`).
  defp selectable(conn, app) do
    conn = no_store(conn)

    case Request.build(conn, app) do
      {:unauthenticated, conn} ->
        send_status(conn, 401)

      {:refused, conn} ->
        conn

      {:ok, conn, ctx} ->
        query = Plug.Conn.Query.decode(conn.query_string)

        cond do
          not ctx.principal.authenticated? ->
            send_status(conn, 401)

          query["purpose"] not in ["select", "revalidate"] ->
            send_status(conn, 400)

          true ->
            requested = query["rehearsal"]
            caller = Cratis.Arc.Switching.caller(ctx)

            selectable =
              Cratis.Arc.Switching.selectable(
                app,
                caller,
                if(is_binary(requested), do: requested)
              )

            audit_selection(app, ctx, query["purpose"], requested, selectable)
            json(conn, 200, selectable)
        end
    end
  end

  # Only real changes are audited: a confirmed or refused selection, and a revalidation that no longer holds.
  defp audit_selection(app, ctx, purpose, rehearsal, selectable)
       when is_binary(rehearsal) do
    if String.trim(rehearsal) != "" do
      confirmed? =
        selectable["refusal"] == nil and
          Enum.any?(
            selectable["rehearsals"],
            &(String.downcase(&1) == String.downcase(String.trim(rehearsal)))
          )

      action =
        case {purpose, confirmed?} do
          {"select", true} -> :rehearsal_selection_confirmed
          {"select", false} -> :rehearsal_selection_refused
          {"revalidate", false} -> :rehearsal_revalidation_refused
          _still_holds -> nil
        end

      if action do
        # Only a valid name is recorded, so a caller cannot write arbitrary text into the audit trail.
        Cratis.Arc.Audit.record(app, %Cratis.Arc.Audit.Record{
          action: action,
          subject: ctx.principal.id,
          tenant: ctx.tenant,
          rehearsal: if(Cratis.Arc.Rehearsals.valid_name?(rehearsal), do: rehearsal),
          detail: selectable["overridePermission"],
          refusal: if(confirmed?, do: nil, else: selectable["refusal"] || "forbidden")
        })
      end
    end

    :ok
  end

  defp audit_selection(_app, _ctx, _purpose, _rehearsal, _selectable), do: :ok

  defp route_opts(config),
    do: [route_prefix: config[:route_prefix], segments_to_skip: config[:segments_to_skip]]

  @doc false
  def schema(fields) do
    properties =
      Map.new(fields, fn f -> {Cratis.Arc.Naming.camel(f.name), type_schema(f.type)} end)

    required = for f <- fields, f.required?, do: Cratis.Arc.Naming.camel(f.name)
    %{"type" => "object", "properties" => properties, "required" => required}
  end

  @doc false
  def type_schema(:string), do: %{"type" => "string"}
  def type_schema(:integer), do: %{"type" => "integer"}
  def type_schema(:float), do: %{"type" => "number"}
  def type_schema(:boolean), do: %{"type" => "boolean"}
  def type_schema(:uuid), do: %{"type" => "string", "format" => "uuid"}
  def type_schema(:date), do: %{"type" => "string", "format" => "date"}
  def type_schema(:datetime), do: %{"type" => "string", "format" => "date-time"}
  def type_schema(:map), do: %{"type" => "object"}
  def type_schema({:list, inner}), do: %{"type" => "array", "items" => type_schema(inner)}

  def type_schema(module) when is_atom(module) do
    cond do
      Cratis.Arc.Types.concept?(module) -> type_schema(Cratis.Arc.Types.concept_primitive(module))
      Cratis.Arc.Types.schema?(module) -> schema(module.__arc_schema__())
      true -> %{}
    end
  end

  # The shape of the identity details, from the provider's declared details type.
  defp identity_schema(%{identity_provider: nil}, _config), do: %{}

  defp identity_schema(%{identity_provider: provider}, _config) do
    with true <- function_exported?(provider, :__arc_details__, 0),
         type when not is_nil(type) <- provider.__arc_details__(),
         true <- Cratis.Arc.Types.schema?(type) do
      schema(type.__arc_schema__())
    else
      _ -> %{}
    end
  end

  defp users(state, _config) do
    for provider <- state.users_providers,
        user <- provider.users(),
        do: Cratis.Arc.Identity.User.to_wire(user)
  end

  # How a development tool presents the selected tenant and user: the header that selects the tenant (`nil` when
  # something else does), whether the headers below carry the identity, and the headers to add.
  defp context(_state, config) do
    context = Keyword.get(config, :development_context, [])

    %{
      "tenantHeader" => Cratis.Arc.Tenancy.header_name(config),
      "replaceIdentityHeaders" => Keyword.get(context, :replace_identity_headers, false) == true,
      "headers" =>
        for header <- Keyword.get(context, :headers, []) do
          header = Map.new(header)

          %{
            "name" => Map.fetch!(header, :name),
            "value" => Map.get(header, :value, ""),
            "description" => Map.get(header, :description, "")
          }
        end
    }
  end

  defp tenants(state, _config) do
    for provider <- state.tenants_providers,
        tenant <- provider.tenants(),
        do: %{"id" => tenant.id, "name" => tenant.name}
  end

  # `/.cratis/me` is registered only when an identity details provider exists. 401 and 403 carry
  # no body, and every response is private: it holds per-user data.
  defp identity(conn, app, state) do
    case state.identity_provider do
      nil ->
        conn

      _provider ->
        conn = no_store(conn)

        case Request.build(conn, app) do
          {:unauthenticated, conn} ->
            send_status(conn, 401)

          {:refused, conn} ->
            conn

          {:ok, conn, ctx} ->
            result = Cratis.Arc.Identity.resolve(app, ctx.principal, tenant: ctx.tenant)

            case Cratis.Arc.Identity.Result.status(result) do
              200 -> json(conn, 200, me(app, ctx, result))
              status -> send_status(conn, status)
            end
        end
    end
  end

  # The identity, the rehearsal the request runs in and what the caller can switch.
  defp me(app, ctx, result) do
    result
    |> Cratis.Arc.Identity.Result.to_wire()
    |> Map.put("rehearsal", Cratis.Arc.Rehearsals.name(ctx))
    |> Map.put(
      "switching",
      Cratis.Arc.Switching.describe(app, Cratis.Arc.Switching.caller(ctx), ctx.rehearsal)
    )
  end

  defp no_store(conn) do
    conn
    |> put_resp_header("cache-control", "no-store, private")
    |> put_resp_header("vary", "cookie")
  end

  defp send_status(conn, status), do: conn |> send_resp(status, "") |> halt()

  defp json(conn, status, body), do: Cratis.Arc.Plug.respond(conn, status, body)
end
