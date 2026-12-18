# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.IdentityTest do
  # Application configuration is global, so these specs are not async.
  use ExUnit.Case

  import Plug.Conn
  import Plug.Test

  alias Cratis.Arc.{CommandResult, LiveView, Principal, QueryResult}

  @app ArcFixtures.App

  defmodule DetailsRolesProvider do
    use Cratis.Arc.Identity.Provider

    alias Cratis.Arc.Identity.Details

    @impl true
    def details(%{id: "unicode"}),
      do: %Details{roles: ["\u{10000}", "\u2000", "role", nil]}

    def details(%{id: "no-provider-roles"}), do: %Details{roles: nil}

    def details(%{name: "banned"}),
      do: %Details{authorized?: false, details: %{admitted: false}, roles: ["B"]}

    def details(_context), do: %Details{roles: ["a", "A", "B", " \t"]}
  end

  defmodule ChangeProtectedValue do
    use Cratis.Arc.Command
    authorize roles: ["B"]

    @impl true
    def handle(_command, _context), do: {:ok, true}
  end

  defmodule ProtectedValues do
    use Cratis.Arc.ReadModel, model: ArcFixtures.Authors.Author

    query :list, many: true, authorize: [roles: ["B"]] do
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

  defp call(conn), do: Cratis.Arc.Plug.call(conn, Cratis.Arc.Plug.init(application: @app))
  defp signed_in(conn, principal), do: assign(conn, :arc_principal, principal)

  defp identity_socket(principal) do
    %Phoenix.LiveView.Socket{
      assigns: %{__changed__: %{}, arc_application: @app, arc_principal: principal}
    }
    |> LiveView.assign_identity(:identity)
  end

  describe "/.cratis/me" do
    test "an anonymous caller is a 401 with no body and a private response" do
      conn = conn(:get, "/.cratis/me") |> call()

      assert conn.status == 401
      assert conn.resp_body == ""
      assert get_resp_header(conn, "cache-control") == ["no-store, private"]
      assert get_resp_header(conn, "vary") == ["cookie"]
    end

    test "a signed-in caller gets id, name, flags, roles and typed details" do
      principal =
        Cratis.Arc.Principal.new("u1", "Ada",
          roles: ["editor"],
          claims: %{"department" => "Engineering"}
        )

      conn = conn(:get, "/.cratis/me") |> signed_in(principal) |> call()

      assert conn.status == 200
      body = Jason.decode!(conn.resp_body)

      assert Enum.sort(Map.keys(body)) ==
               ~w(details id isAuthenticated isAuthorized name rehearsal roles switching)

      assert %{
               "id" => "u1",
               "name" => "Ada",
               "isAuthenticated" => true,
               "isAuthorized" => true,
               "roles" => ["editor"],
               "details" => %{"displayName" => "Hello Ada", "department" => "Engineering"},
               "rehearsal" => nil,
               "switching" => %{
                 "tenant" => "fixed",
                 "rehearsal" => "fixed",
                 "user" => "fixed",
                 "overrides" => "none"
               }
             } = body

      assert get_resp_header(conn, "cache-control") == ["no-store, private"]
    end

    test "a provider can refuse an authenticated user with a 403" do
      conn =
        conn(:get, "/.cratis/me") |> signed_in(Cratis.Arc.Principal.new("u2", "banned")) |> call()

      assert conn.status == 403
      assert conn.resp_body == ""
    end

    test "is not served when the application has no identity provider" do
      defmodule NoIdentityApp do
        use Cratis.Arc.Application, otp_app: :cratis_arc, artifacts: []
      end

      conn =
        conn(:get, "/.cratis/me")
        |> Cratis.Arc.Plug.call(Cratis.Arc.Plug.init(application: NoIdentityApp))

      refute conn.halted
    end
  end

  describe "details-provider display roles" do
    setup do
      configure(identity_details: DetailsRolesProvider)
      :ok
    end

    for {id, principal_roles, expected} <- [
          {"shared-example", ["Z", "a", "", "Z"], ["A", "B", "Z", "a"]},
          {"unicode", ["\uE000", " role ", "\u0085", "\u001C"],
           ["\u001C", " role ", "role", "\u{10000}", "\uE000"]},
          {"no-provider-roles", ["Z", "", "A", "Z"], ["A", "Z"]}
        ] do
      test "HTTP and LiveView agree without changing the principal (#{id})" do
        principal = Principal.new(unquote(id), "Ada", roles: unquote(principal_roles))
        expected = unquote(expected)

        conn = conn(:get, "/.cratis/me") |> signed_in(principal) |> call()
        socket = identity_socket(principal)

        assert conn.status == 200
        assert %{"roles" => ^expected} = Jason.decode!(conn.resp_body)
        assert %{authorized?: true, roles: ^expected} = socket.assigns.identity
        assert conn.assigns.arc_principal == principal
        assert LiveView.context(socket).principal == principal
      end
    end

    test "provider denial stays a 403 and the LiveView identity does not gain display roles" do
      principal = Principal.new("u2", "banned", roles: ["Z", "a", "Z"])

      conn = conn(:get, "/.cratis/me") |> signed_in(principal) |> call()
      socket = identity_socket(principal)

      assert conn.status == 403
      assert conn.resp_body == ""

      assert %{
               authenticated?: true,
               authorized?: false,
               roles: ["Z", "a", "Z"],
               details: %{admitted: false}
             } =
               socket.assigns.identity
    end

    test "an identity-only role cannot authorize a command or query" do
      socket = identity_socket(Principal.new("u1", "Ada", roles: ["Z"]))

      assert "B" in socket.assigns.identity.roles

      assert {:error, %CommandResult{authorized?: false}} =
               LiveView.execute(socket, %ChangeProtectedValue{})

      socket = LiveView.assign_query(socket, :values, ProtectedValues, :list)
      assert %QueryResult{authorized?: false} = socket.assigns.values_result
    end

    test "the same role on the principal authorizes the command and query" do
      socket = identity_socket(Principal.new("u1", "Ada", roles: ["Z", "B"]))

      assert {:ok, %CommandResult{response: true}} =
               LiveView.execute(socket, %ChangeProtectedValue{})

      socket = LiveView.assign_query(socket, :values, ProtectedValues, :list)
      assert %QueryResult{authorized?: true} = socket.assigns.values_result
    end
  end

  describe "discovery routes" do
    test "the details schema describes the provider's declared type" do
      conn =
        conn(:get, "/.cratis/identity-details/schema")
        |> signed_in(Cratis.Arc.Principal.new("u1", "Ada"))
        |> call()

      assert %{
               "type" => "object",
               "properties" => %{
                 "displayName" => %{"type" => "string"},
                 "department" => %{"type" => "string"}
               },
               "required" => ["displayName"]
             } = Jason.decode!(conn.resp_body)
    end

    test "users and tenants list what the providers contribute, privately" do
      principal = Cratis.Arc.Principal.new("u1", "Ada")

      users = conn(:get, "/.cratis/users") |> signed_in(principal) |> call()
      tenants = conn(:get, "/.cratis/tenants") |> signed_in(principal) |> call()

      assert [
               %{
                 "microsoftIdentity" => %{
                   "identityProvider" => "dev",
                   "userId" => "ada@example.com",
                   "userDetails" => "Ada",
                   "userRoles" => ["editor"],
                   "claims" => [%{"typ" => "department", "val" => "Engineering"}]
                 },
                 "details" => %{"department" => "Engineering"}
               }
             ] = Jason.decode!(users.resp_body)

      assert [%{"id" => "acme", "name" => "ACME"}] = Jason.decode!(tenants.resp_body)
      assert get_resp_header(users.resp_body && users, "cache-control") == ["no-store, private"]
    end

    test "the context names the tenant header and lists the headers a tool should send" do
      configure(
        introspection: :anonymous,
        tenancy: [resolver: :header, header: "X-Tenant"],
        development_context: [
          replace_identity_headers: true,
          headers: [
            %{name: "x-client-id", value: "{user.id}", description: "The subject"},
            [name: "x-org-id", value: "{user.claims.org_id}"]
          ]
        ]
      )

      response = conn(:get, "/.cratis/context") |> call()

      assert Jason.decode!(response.resp_body) == %{
               "tenantHeader" => "x-tenant",
               "replaceIdentityHeaders" => true,
               "headers" => [
                 %{
                   "name" => "x-client-id",
                   "value" => "{user.id}",
                   "description" => "The subject"
                 },
                 %{"name" => "x-org-id", "value" => "{user.claims.org_id}", "description" => ""}
               ]
             }

      assert get_resp_header(response, "cache-control") == ["no-store, private"]
    end

    test "the context defaults to the header of the tenancy resolver and no headers" do
      configure(introspection: :anonymous)

      assert %{
               "tenantHeader" => "x-cratis-tenant-id",
               "replaceIdentityHeaders" => false,
               "headers" => []
             } =
               conn(:get, "/.cratis/context")
               |> call()
               |> Map.fetch!(:resp_body)
               |> Jason.decode!()
    end

    test "the context has no tenant header when something else selects the tenant" do
      configure(introspection: :anonymous, tenancy: [resolver: :query])

      assert %{"tenantHeader" => nil} =
               conn(:get, "/.cratis/context")
               |> call()
               |> Map.fetch!(:resp_body)
               |> Jason.decode!()
    end

    test "the context is not served when discovery is off" do
      configure(introspection: false)

      assert conn(:get, "/.cratis/context") |> call() |> Map.fetch!(:state) == :unset
    end

    test "authentication failure remains terminal even for anonymous discovery" do
      configure(
        introspection: :anonymous,
        authentication: [Cratis.Arc.Authentication.MicrosoftIdentityPlatform],
        trust_forwarded_identity_headers: true
      )

      request =
        conn(:get, "/.cratis/users")
        |> put_req_header("x-ms-client-principal", "invalid")
        |> put_req_header("x-ms-client-principal-id", "u")
        |> put_req_header("x-ms-client-principal-name", "n")

      response = call(request)
      assert response.status == 401
      assert Jason.decode!(response.resp_body) == %{"message" => "Authentication failed."}

      assert get_resp_header(response, "cache-control") ==
               get_resp_header(request, "cache-control")

      configure(introspection: false)
      assert call(request) == request
    end

    test "they follow the discovery access setting" do
      assert (conn(:get, "/.cratis/users") |> call()).status == 401
      assert (conn(:get, "/.cratis/identity-details/schema") |> call()).status == 401

      configure(introspection: :anonymous)
      assert (conn(:get, "/.cratis/users") |> call()).status == 200

      configure(introspection: false)
      refute (conn(:get, "/.cratis/users") |> call()).halted
    end
  end

  describe "Cratis.Arc.Authentication.MicrosoftIdentityPlatform" do
    @payload %{
               identityProvider: "aad",
               userId: "alice@contoso.com",
               userDetails: "Alice",
               userRoles: ["anonymous", "authenticated"],
               claims: [
                 %{typ: "department", val: "Engineering"},
                 %{
                   typ: "http://schemas.microsoft.com/ws/2008/06/identity/claims/role",
                   val: "editor"
                 }
               ]
             }
             |> Jason.encode!()
             |> Base.encode64()

    defp principal_conn(headers) do
      Enum.reduce(headers, conn(:get, "/.cratis/me"), fn {k, v}, conn ->
        put_req_header(conn, k, v)
      end)
    end

    test "ignores the unsigned headers unless the host trusts them" do
      configure(authentication: [Cratis.Arc.Authentication.MicrosoftIdentityPlatform])

      conn = principal_conn([{"x-ms-client-principal", @payload}]) |> call()

      assert conn.status == 401
    end

    test "builds the principal from the headers when trusted" do
      configure(
        authentication: [Cratis.Arc.Authentication.MicrosoftIdentityPlatform],
        trust_forwarded_identity_headers: true
      )

      conn =
        principal_conn([
          {"x-ms-client-principal", @payload},
          {"x-ms-client-principal-id", "UTF-8''alice%40contoso.com"},
          {"x-ms-client-principal-name", "Alice Developer"}
        ])
        |> call()

      assert conn.status == 200

      assert %{
               "id" => "alice@contoso.com",
               "name" => "Alice",
               "roles" => roles,
               "details" => %{
                 "displayName" => "Hello Alice",
                 "department" => "Engineering"
               }
             } = Jason.decode!(conn.resp_body)

      assert Enum.sort(roles) == ["anonymous", "authenticated", "editor"]
    end

    test "needs all three headers, otherwise the request is left to the next handler" do
      configure(
        authentication: [Cratis.Arc.Authentication.MicrosoftIdentityPlatform],
        trust_forwarded_identity_headers: true
      )

      conn = principal_conn([{"x-ms-client-principal", @payload}]) |> call()

      assert conn.status == 401
    end

    test "the name falls back to the header only when the principal has none" do
      configure(
        authentication: [Cratis.Arc.Authentication.MicrosoftIdentityPlatform],
        trust_forwarded_identity_headers: true
      )

      nameless =
        %{"userId" => "u", "userDetails" => "", "userRoles" => [], "claims" => []}
        |> Jason.encode!()
        |> Base.encode64()

      conn =
        principal_conn([
          {"x-ms-client-principal", nameless},
          {"x-ms-client-principal-id", "u"},
          {"x-ms-client-principal-name", "From Header"}
        ])
        |> call()

      assert %{"name" => "From Header"} = Jason.decode!(conn.resp_body)
    end

    test "a payload that is not a client principal fails the request" do
      configure(
        authentication: [Cratis.Arc.Authentication.MicrosoftIdentityPlatform],
        trust_forwarded_identity_headers: true
      )

      conn =
        principal_conn([
          {"x-ms-client-principal", "not-base64-json"},
          {"x-ms-client-principal-id", "u"},
          {"x-ms-client-principal-name", "n"}
        ])
        |> call()

      assert conn.status == 401
    end

    test "a request without the headers is left to the next handler" do
      configure(
        authentication: [
          Cratis.Arc.Authentication.MicrosoftIdentityPlatform,
          Cratis.Arc.Authentication.FromAssigns
        ],
        trust_forwarded_identity_headers: true
      )

      conn =
        conn(:get, "/.cratis/me") |> signed_in(Cratis.Arc.Principal.new("u1", "Ada")) |> call()

      assert conn.status == 200
    end
  end

  describe "Cratis.Arc.Identity.resolve/2" do
    test "an anonymous principal is unauthenticated without calling the provider" do
      assert %Cratis.Arc.Identity.Result{authenticated?: false} =
               Cratis.Arc.Identity.resolve(@app, Cratis.Arc.Principal.anonymous())
    end

    test "roles reach the provider as claims" do
      defmodule ClaimsProvider do
        use Cratis.Arc.Identity.Provider

        @impl true
        def details(%Cratis.Arc.Identity.Context{claims: claims}),
          do: {:ok, %{claims: Enum.map(claims, &Tuple.to_list/1)}}
      end

      configure(identity_details: ClaimsProvider)

      result =
        Cratis.Arc.Identity.resolve(
          @app,
          Cratis.Arc.Principal.new("u1", "Ada", roles: ["editor"])
        )

      assert result.details.claims == [["role", "editor"]]
    end
  end
end
