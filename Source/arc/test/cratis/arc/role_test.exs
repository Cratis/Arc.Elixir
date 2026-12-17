# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.RoleTest do
  use ExUnit.Case, async: false

  import Plug.Test

  alias Cratis.Arc.{AuthorizationManifest, Role}

  doctest Cratis.Arc.Role

  @app ArcRoles.App

  defmodule StartupApp do
    use Cratis.Arc.Application, otp_app: :cratis_arc, artifacts: [ArcRoles.Reader]
  end

  defp call(conn), do: Cratis.Arc.Plug.call(conn, Cratis.Arc.Plug.init(application: @app))

  setup do
    start_supervised!({@app, []})
    :ok
  end

  describe "a role module" do
    test "is named after its module unless it gives a name" do
      assert Role.name(ArcRoles.Reader) == "Reader"
      assert Role.name(ArcRoles.Maintainer) == "workspace-maintainer"
      assert Role.name("Auditor") == "Auditor"
    end

    test "declares what it says" do
      assert Role.declaration(ArcRoles.Maintainer) == %{
               name: "workspace-maintainer",
               description: "Runs the workspace.",
               carries: ["Reader", "cratis-identity:access-administrator"],
               operator_only: true,
               system_owner: false
             }
    end

    test "a system owner role says so, and no other role does" do
      assert Role.declaration(ArcRoles.Staff).system_owner
      refute Role.declaration(ArcRoles.Reader).system_owner
    end

    test "is refused when it is not a role" do
      assert_raise ArgumentError, ~r/is not a role/, fn -> Role.name(String) end
    end

    test "is accepted wherever a role is named" do
      descriptor =
        Cratis.Arc.Application.state(@app).commands
        |> Enum.find(&(&1.module == ArcRoles.Workspace.Rename))

      assert descriptor.authorization.roles == ["workspace-maintainer", "Reader"]
      assert descriptor.authorization.authenticated?
    end
  end

  describe "starting an Arc application" do
    setup do
      on_exit(fn -> Application.delete_env(:cratis_arc, StartupApp) end)
    end

    for {field, value} <- [description: "Says something else", carries: ["Auditor"]] do
      test "refuses conflicting role declarations with different #{field}" do
        declaration =
          Keyword.put(
            [name: "Reader", description: "Reads the workspace."],
            unquote(field),
            unquote(value)
          )

        Application.put_env(:cratis_arc, StartupApp, roles: [declaration])

        assert {:error, {{%ArgumentError{} = error, _stacktrace}, _child}} =
                 start_supervised(StartupApp)

        assert Exception.message(error) =~ "Reader"
      end
    end

    test "accepts identical role declarations" do
      Application.put_env(:cratis_arc, StartupApp,
        roles: [[name: "Reader", description: "Reads the workspace."]]
      )

      assert {:ok, _pid} = start_supervised(StartupApp)
    end
  end

  describe "the authorization manifest" do
    test "holds declared and referenced roles in order of name" do
      manifest = AuthorizationManifest.build(Cratis.Arc.Application.state(@app))

      assert Enum.map(manifest["roles"], & &1["name"]) == [
               "Auditor",
               "Reader",
               "Staff",
               "Support",
               "workspace-maintainer"
             ]

      assert %{"description" => "", "carries" => [], "operatorOnly" => false} =
               Enum.at(manifest["roles"], 0)

      assert Enum.at(manifest["roles"], 2)["systemOwner"] == true
      assert Enum.at(manifest["roles"], 1)["systemOwner"] == false

      assert Enum.at(manifest["roles"], 4) == %{
               "name" => "workspace-maintainer",
               "description" => "Runs the workspace.",
               "carries" => ["Reader", "cratis-identity:access-administrator"],
               "operatorOnly" => true,
               "systemOwner" => false
             }
    end

    test "holds what every operation requires" do
      manifest = AuthorizationManifest.build(Cratis.Arc.Application.state(@app))

      rename = Enum.find(manifest["operations"], &(&1["name"] == "ArcRoles.Workspace.Rename"))
      assert rename["kind"] == "Command"
      assert rename["roles"] == ["Reader", "workspace-maintainer"]
      assert rename["allowsAnonymous"] == false
    end

    test "refuses a role declared twice with different content" do
      state = Cratis.Arc.Application.state(@app)
      state = put_in(state.config[:roles], [[name: "Reader", description: "Says something else"]])

      assert_raise ArgumentError, ~r/declared more than once/, fn ->
        AuthorizationManifest.build(state)
      end
    end

    test "refuses a role that carries itself" do
      state = Cratis.Arc.Application.state(@app)
      state = put_in(state.config[:roles], [[name: "Loop", carries: ["Loop"]]])

      assert_raise ArgumentError, ~r/carries itself/, fn -> AuthorizationManifest.build(state) end
    end

    test "is served at the discovery route" do
      conn =
        conn(:get, "/.cratis/authorization")
        |> Plug.Conn.assign(:arc_principal, Cratis.Arc.Test.principal())
        |> call()

      assert conn.status == 200
      assert %{"roles" => [_ | _], "operations" => [_ | _]} = Jason.decode!(conn.resp_body)
    end
  end
end
