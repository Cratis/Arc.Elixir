# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.AvailabilityOverridesTest do
  use ExUnit.Case, async: false

  import Plug.Test
  import Plug.Conn

  alias Cratis.Arc.Availability.{Memory, Overrides}
  alias Cratis.Arc.Rehearsals.Context
  alias Cratis.Arc.Structure

  doctest Cratis.Arc.Availability.Overrides

  @app ArcAvail.App

  setup do
    previous = Application.get_env(:cratis_arc, @app)
    start_supervised!({@app, []})
    start_supervised!({Memory, app: @app})

    on_exit(fn ->
      if previous,
        do: Application.put_env(:cratis_arc, @app, previous),
        else: Application.delete_env(:cratis_arc, @app)

      Cratis.Arc.Application.refresh(@app)
    end)

    :ok
  end

  defp development_host do
    Application.put_env(:cratis_arc, @app, development_host: true)
    Cratis.Arc.Application.refresh(@app)
  end

  defp manifest, do: Cratis.Arc.Application.state(@app).availability.overrides_manifest

  # A context carrying overrides as far as the permission lets them apply.
  defp with_overrides(overrides, permission \\ :widen) do
    %Context{
      overrides: "v1",
      permission: permission,
      availability: overrides |> Overrides.normalize() |> Overrides.permitted_by(permission),
      trust: :scope
    }
  end

  defp dock(opts \\ []),
    do:
      Cratis.Arc.execute(
        @app,
        {ArcAvail.Fleet.Gated.Dock, %{"vesselId" => "v"}},
        Keyword.merge([principal: Cratis.Arc.Principal.new("u", "U"), tenant: "acme"], opts)
      )

  defp call(conn), do: Cratis.Arc.Plug.call(conn, Cratis.Arc.Plug.init(application: @app))

  defp authenticated(conn), do: assign(conn, :arc_principal, Cratis.Arc.Test.principal())

  # The slice of Dock, and the path above it.
  defp dock_slice do
    part =
      Enum.find(
        Cratis.Arc.Application.state(@app).availability.list,
        &(&1.name == "ArcAvail.Fleet.Gated.Dock")
      )

    Structure.location_segments(part.module, part.feature, part.slice)
  end

  defp dock_path, do: Enum.join(dock_slice(), "/")
  defp dock_parent, do: hd(dock_slice())

  describe "the v1 encoding" do
    @vector Overrides.manifest(["Plus", "Preview"], ["Fleet", "Fleet/Billing"])

    test "the published vector has its manifest version" do
      assert @vector.entries == [
               "audience:Plus",
               "audience:Preview",
               "part:Fleet",
               "part:Fleet/Billing"
             ]

      assert @vector.version == "69cd5d8b63aa83f5"
    end

    test "the published vector switches Plus on and Fleet/Billing off" do
      assert Overrides.encode(@vector, %{"audience:Plus" => :on, "part:Fleet/Billing" => :off}) ==
               "v1.69cd5d8b63aa83f5.gQ"

      assert {:ok, overrides} = Overrides.decode("v1.69cd5d8b63aa83f5.gQ", @vector)

      assert overrides == %Overrides{
               enabled_audiences: ["Plus"],
               disabled_paths: ["Fleet/Billing"]
             }
    end

    test "trailing zero bytes are left out, and nothing switched is no bytes" do
      manifest = Overrides.manifest(["A", "B", "C", "D", "E"], [])
      assert Overrides.encode(manifest, %{"audience:A" => :on}) == "v1.#{manifest.version}.AQ"
      assert Overrides.encode(manifest, %{}) == "v1.#{manifest.version}."
      assert {:ok, %Overrides{} = none} = Overrides.decode("v1.#{manifest.version}.", manifest)
      assert Overrides.empty?(none)
    end

    test "entries are sorted ordinal and de-duplicated" do
      manifest = Overrides.manifest(["b", "B", "a", "B"], ["Z", "A/B", "A"])

      assert manifest.entries == [
               "audience:B",
               "audience:a",
               "audience:b",
               "part:A",
               "part:A/B",
               "part:Z"
             ]
    end

    test "a reserved value drops the overrides" do
      assert Overrides.decode("v1.69cd5d8b63aa83f5.Aw", @vector) == {:error, :reserved_value}
    end

    test "another manifest version drops the overrides" do
      assert Overrides.decode("v1.0123456789abcdef.gQ", @vector) ==
               {:error, :manifest_version_mismatch}
    end

    test "another encoding drops the overrides" do
      assert Overrides.decode("v2.69cd5d8b63aa83f5.gQ", @vector) ==
               {:error, :unsupported_encoding}
    end

    test "malformed text drops the overrides" do
      for text <- [
            "",
            "v1",
            "v1.69cd5d8b63aa83f5",
            "v1.69CD5D8B63AA83F5.gQ",
            "v1.69cd5d8b63aa83f5.gQ.x",
            "v1.69cd5d8b63aa83f5.gR",
            "v1.69cd5d8b63aa83f5.gQ==",
            "v1.69cd5d8b63aa83f5.g+",
            "v1.69cd5d8b63aa83f5.gQAA",
            String.duplicate("a", 16_385)
          ] do
        assert Overrides.decode(text, @vector) == {:error, :malformed}, text
      end
    end

    test "bits beyond the entries drop the overrides" do
      manifest = Overrides.manifest(["A"], [])
      assert Overrides.decode("v1.#{manifest.version}.BA", manifest) == {:error, :malformed}
    end

    test "a permission keeps what it allows" do
      overrides = %Overrides{
        enabled_audiences: ["Plus"],
        disabled_audiences: ["Preview"],
        enabled_paths: ["Fleet"],
        disabled_paths: ["Fleet/Billing"]
      }

      assert Overrides.permitted_by(overrides, :widen) == overrides

      assert Overrides.permitted_by(overrides, :narrow) == %Overrides{
               disabled_audiences: ["Preview"],
               disabled_paths: ["Fleet/Billing"]
             }

      assert Overrides.permitted_by(overrides, :none) == Overrides.none()
    end
  end

  describe "applied to a request" do
    test "the manifest holds the declared audiences and every module, feature and slice path" do
      assert manifest().entries == [
               "audience:Admin",
               "audience:Plus",
               "audience:Preview",
               "part:Fleet",
               "part:Fleet/Gated",
               "part:Fleet/Open",
               "part:Fleet/Plain"
             ]
    end

    test "an audience switched on opens the gates it satisfies" do
      refute dock().authorized?
      assert dock(rehearsal: with_overrides(%Overrides{enabled_audiences: ["Plus"]})).authorized?
    end

    test "an audience switched off closes the gates that need it" do
      Memory.grant({:tenant, "acme"}, "Plus")
      assert dock().authorized?
      refute dock(rehearsal: with_overrides(%Overrides{disabled_audiences: ["Plus"]})).authorized?
    end

    test "an audience the definition does not declare is never matched" do
      refute dock(rehearsal: with_overrides(%Overrides{enabled_audiences: ["Platinum"]})).authorized?
    end

    test "a path switched off is not available whatever its gates say" do
      Memory.grant(:system, "Plus")
      refused = dock(rehearsal: with_overrides(%Overrides{disabled_paths: [dock_path()]}))
      refute refused.authorized?
      assert refused.authorization_failure_reason == "NotAvailable"
    end

    test "a path switched on is available whatever its gates say" do
      assert dock(rehearsal: with_overrides(%Overrides{enabled_paths: [dock_parent()]})).authorized?
    end

    test "switching off wins over switching on" do
      overrides = %Overrides{enabled_paths: [dock_parent()], disabled_paths: [dock_parent()]}
      refute dock(rehearsal: with_overrides(overrides)).authorized?
    end

    test "a suspension is never overridden" do
      Memory.suspend(dock_path())
      refused = dock(rehearsal: with_overrides(%Overrides{enabled_paths: [dock_parent()]}))
      assert refused.authorization_failure_reason == "Suspended"
    end

    test "a narrow permission cannot switch anything on" do
      refute dock(rehearsal: with_overrides(%Overrides{enabled_paths: [dock_parent()]}, :narrow)).authorized?
    end

    test "overrides change nothing for anyone else" do
      assert dock(rehearsal: with_overrides(%Overrides{enabled_paths: [dock_parent()]})).authorized?
      refute dock().authorized?
    end
  end

  describe "over HTTP" do
    test "overrides sent to a development host apply to that request" do
      development_host()
      text = Overrides.encode(manifest(), %{("part:" <> dock_path()) => :on})

      conn =
        conn(:post, "/api/fleet/gated/dock", Jason.encode!(%{"vesselId" => "v"}))
        |> put_req_header("content-type", "application/json")
        |> put_req_header("x-cratis-availability-overrides", text)
        |> call()

      assert conn.status == 200

      refused =
        conn(:post, "/api/fleet/gated/dock", Jason.encode!(%{"vesselId" => "v"}))
        |> put_req_header("content-type", "application/json")
        |> call()

      assert refused.status == 403
    end

    test "overrides encoded against another manifest are dropped, never refused" do
      development_host()

      conn =
        conn(:post, "/api/fleet/gated/dock", Jason.encode!(%{"vesselId" => "v"}))
        |> put_req_header("content-type", "application/json")
        |> put_req_header("x-cratis-availability-overrides", "v1.0123456789abcdef.AQ")
        |> call()

      assert conn.status == 403
      assert %{"authorizationFailureReason" => "NotAvailable"} = Jason.decode!(conn.resp_body)
    end

    test "the model carries the manifest, the audiences and the overrides of the request" do
      development_host()
      text = Overrides.encode(manifest(), %{"audience:Plus" => :on})

      conn =
        conn(:get, "/.cratis/availability/model")
        |> put_req_header("x-cratis-availability-overrides", text)
        |> authenticated()
        |> call()

      assert conn.status == 200
      assert get_resp_header(conn, "cache-control") == ["no-store, private"]
      body = Jason.decode!(conn.resp_body)
      assert Enum.map(body["audiences"], & &1["name"]) == ["Plus", "Admin", "Preview"]
      assert body["manifestVersion"] == manifest().version
      assert body["entries"] == manifest().entries
      assert body["overrides"]["enabledAudiences"] == ["Plus"]
    end

    test "the model needs an authenticated caller" do
      assert (conn(:get, "/.cratis/availability/model") |> call()).status == 401
    end

    test "overrides are no longer switched for the whole host" do
      conn =
        conn(:post, "/.cratis/availability/overrides", Jason.encode!(%{}))
        |> put_req_header("content-type", "application/json")
        |> authenticated()
        |> call()

      assert conn.state == :unset
    end

    test "the structure lists the modules, features and slices" do
      conn = conn(:get, "/.cratis/structure") |> authenticated() |> call()
      assert conn.status == 200
      assert %{"modules" => [_ | _]} = Jason.decode!(conn.resp_body)
    end
  end

  describe "the structure" do
    test "nests a part by module, feature and slice" do
      state = Cratis.Arc.Application.state(@app)

      %{"modules" => modules} =
        Structure.build(state.commands, state.read_models, state.config[:segments_to_skip])

      all = collect_slices(modules)

      assert Enum.any?(
               all,
               &(&1["path"] =~ "Gated" and
                   Enum.any?(&1["parts"], fn p ->
                     p["fullName"] == "ArcAvail.Fleet.Gated.Dock" and p["kind"] == "Command"
                   end))
             )
    end

    test "a path covers what is beneath it by whole segments" do
      assert Structure.within?(["Fleet", "Quality", "Scores"], "Fleet/Quality")
      assert Structure.within?(["Fleet", "Quality"], "Fleet/Quality")
      refute Structure.within?(["Fleets", "Quality"], "Fleet")
      refute Structure.within?(["Fleet"], "Fleet/Quality")
      refute Structure.within?(["Fleet"], "")
    end
  end

  defp collect_slices(modules) do
    Enum.flat_map(modules, fn m -> m["slices"] ++ features(m["features"]) end)
  end

  defp features(features),
    do: Enum.flat_map(features, fn f -> f["slices"] ++ features(f["features"]) end)
end
