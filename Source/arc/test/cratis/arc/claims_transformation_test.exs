# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.
defmodule Cratis.Arc.ClaimsTransformationTest do
  # Application configuration is global, so these specs are not async.
  use ExUnit.Case

  import Plug.Conn
  import Plug.Test

  alias Cratis.Arc.Principal

  @app ArcFixtures.App

  defmodule AddsDepartment do
    @behaviour Cratis.Arc.ClaimsTransformation

    @impl true
    def transform(principal, _conn),
      do: {:ok, %{principal | claims: Map.put(principal.claims, "department", "Engineering")}}
  end

  defmodule AddsRoleFromClaim do
    @behaviour Cratis.Arc.ClaimsTransformation

    @impl true
    def transform(%Principal{claims: %{"department" => department}} = principal, _conn),
      do: {:ok, %{principal | roles: principal.roles ++ ["dept:" <> department]}}
  end

  defmodule CannotComplete do
    @behaviour Cratis.Arc.ClaimsTransformation

    @impl true
    def transform(_principal, _conn), do: {:error, :directory_unavailable}
  end

  defmodule DropsTheCaller do
    @behaviour Cratis.Arc.ClaimsTransformation

    @impl true
    def transform(_principal, _conn), do: {:ok, Principal.anonymous()}
  end

  defmodule GrantsEditor do
    @behaviour Cratis.Arc.RolesProvider

    @impl true
    def roles(%Principal{id: "u1"}, _conn), do: {:ok, ["editor", "reader"]}
    def roles(_principal, _conn), do: {:ok, []}
  end

  defmodule GrantsAdmin do
    @behaviour Cratis.Arc.RolesProvider

    @impl true
    def roles(%Principal{roles: roles}, _conn),
      do: {:ok, if("editor" in roles, do: ["admin"], else: [])}
  end

  defmodule RolesUnavailable do
    @behaviour Cratis.Arc.RolesProvider

    @impl true
    def roles(_principal, _conn), do: {:error, :access_unavailable}
  end

  defmodule RolesOfTheWrongKind do
    @behaviour Cratis.Arc.RolesProvider

    @impl true
    def roles(_principal, _conn), do: {:ok, [:editor]}
  end

  defmodule Counting do
    @behaviour Cratis.Arc.RolesProvider

    @impl true
    def roles(_principal, _conn) do
      send(self(), :asked)
      {:ok, []}
    end
  end

  setup do
    previous = Application.get_env(:cratis_arc, @app)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:cratis_arc, @app, previous),
        else: Application.delete_env(:cratis_arc, @app)

      Cratis.Arc.Application.refresh(@app)
    end)

    :ok
  end

  defp configure(opts) do
    Application.put_env(:cratis_arc, @app, opts)
    Cratis.Arc.Application.refresh(@app)
  end

  defp me(principal \\ Principal.new("u1", "Ada", roles: ["viewer"])) do
    conn = conn(:get, "/.cratis/me") |> assign(:arc_principal, principal)
    conn = Cratis.Arc.Plug.call(conn, Cratis.Arc.Plug.init(application: @app))
    {conn.status, if(conn.resp_body == "", do: nil, else: Jason.decode!(conn.resp_body))}
  end

  describe "a claims transformation" do
    test "enriches the principal the identity endpoint serves" do
      configure(claims_transformations: [AddsDepartment])

      assert {200, %{"details" => %{"department" => "Engineering"}}} = me()
    end

    test "runs in order, each seeing what the one before returned" do
      configure(claims_transformations: [AddsDepartment, AddsRoleFromClaim])

      assert {200, %{"roles" => ["dept:Engineering", "viewer"]}} = me()
    end

    test "refuses the request as not authenticated when it cannot complete the principal" do
      configure(claims_transformations: [CannotComplete])

      assert {401, nil} = me()
    end

    test "refuses the request when it returns something that is not an authenticated principal" do
      configure(claims_transformations: [DropsTheCaller])

      assert {401, nil} = me()
    end

    test "does not run for an anonymous caller" do
      configure(roles_providers: [Counting], claims_transformations: [CannotComplete])

      conn = conn(:get, "/.cratis/me")
      conn = Cratis.Arc.Plug.call(conn, Cratis.Arc.Plug.init(application: @app))

      assert conn.status == 401
      refute_received :asked
    end

    test "changes nothing when none is registered" do
      configure([])

      assert {200, %{"roles" => ["viewer"]}} = me()
    end
  end

  describe "a roles provider" do
    test "adds the roles the application grants to those the credential carried" do
      configure(roles_providers: [GrantsEditor])

      assert {200, %{"roles" => ["editor", "reader", "viewer"]}} = me()
    end

    test "never adds a role twice" do
      configure(roles_providers: [GrantsEditor])

      principal = Principal.new("u1", "Ada", roles: ["editor"])
      assert pipeline_context(principal).principal.roles == ["editor", "reader"]
    end

    test "removes nothing the credential carried" do
      configure(roles_providers: [GrantsEditor])

      assert {200, %{"roles" => ["viewer"]}} =
               me(Principal.new("someone", "Else", roles: ["viewer"]))
    end

    test "providers run in order, each seeing the roles the ones before added" do
      configure(roles_providers: [GrantsEditor, GrantsAdmin])

      assert {200, %{"roles" => ["admin", "editor", "reader", "viewer"]}} = me()
    end

    test "run after the claims transformations" do
      configure(claims_transformations: [AddsDepartment], roles_providers: [GrantsEditor])

      assert {200,
              %{
                "roles" => ["editor", "reader", "viewer"],
                "details" => %{"department" => "Engineering"}
              }} =
               me()
    end

    test "refuses the request rather than continuing with fewer roles when the roles are unavailable" do
      configure(roles_providers: [RolesUnavailable])

      assert {401, nil} = me()
    end

    test "refuses roles that are not strings" do
      configure(roles_providers: [RolesOfTheWrongKind])

      assert {401, nil} = me()
    end

    test "authorizes a command by a role the provider granted" do
      configure(roles_providers: [GrantsEditor])

      principal = Principal.new("u1", "Ada", roles: [])
      ctx = pipeline_context(principal)

      assert ctx.principal.roles == ["editor", "reader"]

      assert :ok =
               Cratis.Arc.Authorization.check(
                 Cratis.Arc.Authorization.normalize(roles: ["editor"]),
                 ctx,
                 nil
               )
    end

    test "is asked once per request" do
      configure(roles_providers: [Counting])

      me()

      assert_received :asked
      refute_received :asked
    end
  end

  # What a command sees: the request goes through the same pipeline that builds its context.
  defp pipeline_context(principal) do
    conn = conn(:get, "/") |> assign(:arc_principal, principal)

    {:ok, _conn, ctx} =
      Cratis.Arc.Plug.Request.build(conn, @app)

    ctx
  end
end
