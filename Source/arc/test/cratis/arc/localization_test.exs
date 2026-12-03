# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule ArcLocalizationFixtures.CheckName do
  use Cratis.Arc.Command
  allow_anonymous()

  schema do
    field :name, :string, required: true
    field :number, :integer
  end

  def validate(%__MODULE__{name: "in-use"}, _ctx) do
    {:error,
     Cratis.Arc.Validation.error("Name unavailable", [:name],
       reason_detail: "NameUnavailable",
       message_arguments: %{
         "label" => "name",
         "retry" => false,
         "limit" => 3,
         "ratio" => 0.5,
         "invalid" => [:value],
         "outOfRange" => 9_007_199_254_740_992
       }
     )}
  end

  def validate(_command, _ctx), do: :ok
  def handle(_command, _ctx), do: :ok
end

defmodule ArcLocalizationFixtures.Locale do
  use Cratis.Arc.ReadModel, model: ArcFixtures.Authors.Author
  allow_anonymous()

  query :language, many: false do
    case :persistent_term.get({__MODULE__, :gate}, nil) do
      {test, gate} ->
        send(test, {gate, self(), Cratis.Arc.Localization.ui_language(ctx)})

        receive do
          ^gate -> :ok
        after
          3_000 -> raise "test gate timed out"
        end

      nil ->
        :ok
    end

    {:ok, %ArcFixtures.Authors.Author{name: Cratis.Arc.Localization.ui_language(ctx)}}
  end

  query :by_number, params: [number: :integer], many: false do
    {:ok, %ArcFixtures.Authors.Author{name: Integer.to_string(args.number)}}
  end

  observe :watch_language, params: [cratis_ui_culture: {:string, optional: true}], many: false do
    {:ok,
     %ArcFixtures.Authors.Author{
       name: Cratis.Arc.Localization.ui_language(ctx),
       id: args.cratis_ui_culture || "not-bound"
     }}
  end
end

defmodule ArcLocalizationFixtures.App do
  use Cratis.Arc.Application,
    otp_app: :cratis_arc,
    artifacts: [ArcLocalizationFixtures.CheckName, ArcLocalizationFixtures.Locale]
end

defmodule ArcLocalizationFixtures.Invariant do
  use Cratis.Arc.Application,
    otp_app: :cratis_arc,
    artifacts: [ArcLocalizationFixtures.CheckName, ArcLocalizationFixtures.Locale]
end

defmodule ArcLocalizationFixtures.BadCatalog do
  use Cratis.Arc.Application, otp_app: :cratis_arc, artifacts: []
end

defmodule Cratis.Arc.LocalizationTest do
  use ExUnit.Case, async: false

  import Plug.Conn
  import Plug.Test

  alias ArcLocalizationFixtures.{App, BadCatalog, CheckName, Invariant, Locale}
  alias Cratis.Arc.Localization

  @policy [languages: ["en", "fr", "fr-CA"], default: "en"]
  @catalogs [
    %{"en" => %{"greeting" => "Hello", "notice" => "Notice"}, "fr" => %{"greeting" => "Bonjour"}}
  ]
  @command "/api/check-name"
  @query "/api/language"
  @observable "/api/watch-language"

  defmodule Host do
    use Plug.Builder
    plug(Cratis.Arc.Plug, application: App)
  end

  setup_all do
    Application.put_env(:cratis_arc, App, localization: @policy, message_catalogs: @catalogs)
    start_supervised!(App)
    start_supervised!(Invariant)
    on_exit(fn -> Application.delete_env(:cratis_arc, App) end)
    :ok
  end

  test "framework findings are opt-in in process, independently of any selected language" do
    for app <- [App, Invariant] do
      result = Cratis.Arc.execute(app, {CheckName, %{}}, ui_language: "fr", validate_only: true)

      assert [
               %{
                 message: message,
                 reason: "rule",
                 reason_detail: detail,
                 message_arguments: arguments
               }
             ] = result.validation_results

      refute message == ""

      if app == App do
        assert detail == "Required"
        assert arguments == %{"field" => "name"}
      else
        assert detail == nil
        assert arguments == nil
      end
    end
  end

  test "only localized hosts add language headers and descriptors to wire errors" do
    cases = [
      {"{}", "rule", "Required", %{"field" => "name"}},
      {"null", "malformedRequest", "Arc.CommandBody", nil},
      {~s({"number":"wrong"}), "malformedRequest", "Arc.ArgumentType", %{"field" => "number"}}
    ]

    for {body, reason, detail, arguments} <- cases do
      localized = post(App, body)
      invariant = post(Invariant, body)
      assert localized.status == invariant.status and invariant.status == 400
      assert get_resp_header(localized, "content-language") == ["fr"]
      assert get_resp_header(localized, "vary") == ["Origin, Accept-Language"]
      assert get_resp_header(invariant, "content-language") == []
      assert get_resp_header(invariant, "vary") == ["Origin"]
      assert get_resp_header(invariant, "cache-control") == ["public"]
      assert get_resp_header(localized, "cache-control") == ["public"]
      assert %{"reason" => ^reason, "reasonDetail" => ^detail} = finding = finding(localized)
      assert Map.get(finding, "messageArguments") == arguments
      assert Map.drop(finding, ["reasonDetail", "messageArguments"]) == finding(invariant)
    end
  end

  test "query argument failures only carry named descriptors on localized hosts" do
    for {query, expected_reason, detail} <- [
          {"", "rule", "Required"},
          {"?number=bad", "malformedRequest", "Arc.ArgumentType"}
        ] do
      conn = conn(:get, "/api/by-number" <> query)
      localized = call(conn, App)
      invariant = call(conn(:get, "/api/by-number" <> query), Invariant)
      assert localized.status == 400 and invariant.status == 400
      assert get_resp_header(localized, "content-language") == ["en"]
      assert get_resp_header(invariant, "content-language") == []

      assert %{
               "reason" => ^expected_reason,
               "reasonDetail" => ^detail,
               "messageArguments" => %{"field" => "number"}
             } = finding(localized)

      assert %{"reason" => "malformedRequest"} = prior = finding(invariant)
      refute Map.has_key?(prior, "reasonDetail")
      refute Map.has_key?(prior, "messageArguments")
    end
  end

  test "only parsed negative paging controls get minimum rule descriptors" do
    for {field, detail} <- [{"page", "Arc.PageMin"}, {"pageSize", "Arc.PageSizeMin"}],
        {method, value} <- [{"GET", "-1"}, {"QUERY", -1}] do
      response = paging_request(method, field, value) |> call(App)

      assert response.status == 400

      assert %{
               "reason" => "rule",
               "reasonDetail" => ^detail,
               "messageArguments" => %{"min" => 0}
             } = finding(response)
    end
  end

  test "non-integer paging controls are malformed without a descriptor" do
    for field <- ["page", "pageSize"],
        {method, value} <- [{"GET", "abc"}, {"GET", "-1.5"}, {"QUERY", "abc"}, {"QUERY", -1.5}] do
      paging_request(method, field, value)
      |> call(App)
      |> assert_malformed_query()
    end
  end

  test "malformed QUERY bodies do not invent a descriptor" do
    for body <- ["{", "[]", ~s({"arguments":[]}), ~s({"paging":[]}), ~s({"sorting":[]})] do
      conn("QUERY", @query, body)
      |> call(App)
      |> assert_malformed_query()
    end
  end

  test "authored named scalar arguments survive the wire and unsupported values do not" do
    for app <- [App, Invariant] do
      assert %{"reasonDetail" => "NameUnavailable", "messageArguments" => arguments} =
               finding(post(app, ~s({"name":"in-use"})))

      assert arguments == %{"label" => "name", "retry" => false, "limit" => 3, "ratio" => 0.5}
    end
  end

  test "simultaneous requests retain their negotiated language in the action and response" do
    test = self()
    gate = make_ref()
    :persistent_term.put({Locale, :gate}, {test, gate})
    on_exit(fn -> :persistent_term.erase({Locale, :gate}) end)

    jobs =
      for language <- ["en", "fr"], into: %{} do
        {language,
         Task.async(fn ->
           conn(:get, @query) |> put_req_header("accept-language", language) |> call(App)
         end)}
      end

    for {language, task} <- jobs do
      pid = task.pid
      assert_receive {^gate, ^pid, ^language}, 2_000
    end

    for {_language, task} <- jobs, do: send(task.pid, gate)

    for {language, task} <- jobs do
      response = Task.await(task)
      assert response.status == 200
      assert get_resp_header(response, "content-language") == [language]
      assert Cratis.Arc.Localization.ui_language(response) == language
      assert %{"data" => %{"name" => ^language}} = Jason.decode!(response.resp_body)
    end
  end

  test "background recipients use their own languages, with parent and default fallback" do
    ctx = Cratis.Arc.context(App)

    recipients = [%{language: "en", expected: "Hello"}, %{language: "fr-CA", expected: "Bonjour"}]

    assert Enum.map(recipients, & &1.expected) ==
             Enum.map(recipients, fn recipient ->
               Task.async(fn ->
                 ctx
                 |> Localization.with_ui_language(recipient.language)
                 |> Localization.message("greeting")
               end)
             end)
             |> Enum.map(fn task ->
               {:ok, text} = Task.await(task)
               text
             end)

    assert Localization.ui_language(ctx) == nil
    fr = Localization.with_ui_language(ctx, "fr-CA")
    assert Localization.message(fr, "notice") == {:ok, "Notice"}
    assert Localization.message(fr, "unregistered") == :error
  end

  test "catalog registration rejects duplicate language and ID pairs atomically, then freezes" do
    Application.put_env(:cratis_arc, BadCatalog,
      localization: @policy,
      message_catalogs: @catalogs ++ [%{"FR" => %{"greeting" => "duplicate", "extra" => "new"}}]
    )

    on_exit(fn -> Application.delete_env(:cratis_arc, BadCatalog) end)

    assert_raise ArgumentError, fn -> Cratis.Arc.context(BadCatalog) end

    Application.put_env(:cratis_arc, BadCatalog,
      localization: @policy,
      message_catalogs: @catalogs
    )

    start_supervised!(BadCatalog)
    ctx = Cratis.Arc.context(BadCatalog, ui_language: "fr")
    assert Localization.message(ctx, "extra") == :error

    Application.put_env(:cratis_arc, BadCatalog,
      localization: @policy,
      message_catalogs: [%{"fr" => %{"greeting" => "Changed"}}]
    )

    Cratis.Arc.Application.refresh(BadCatalog)
    assert Localization.message(ctx, "greeting") == {:ok, "Bonjour"}
  end

  test "Bandit handshakes select the stream language without consuming a real query argument" do
    server = start_supervised!({Bandit, plug: Host, port: 0, ip: :loopback})
    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    sse_headers = ["accept: text/event-stream"]

    ws_headers = [
      "connection: Upgrade",
      "upgrade: websocket",
      "sec-websocket-version: 13",
      "sec-websocket-key: dGhlIHNhbXBsZSBub25jZQ=="
    ]

    hint = "?_cratisUiCulture=fr"
    direct = @observable <> hint

    for {path, headers, status, argument} <- [
          {direct, sse_headers, 200, "not-bound"},
          {direct <> "&cratisUiCulture=caller-value", sse_headers, 200, "caller-value"},
          {"/.cratis/queries/sse" <> hint, [], 200, nil},
          {direct, ws_headers, 101, nil},
          {"/.cratis/queries/ws" <> hint, ws_headers, 101, nil},
          {"/.cratis/queries/ws" <> hint, Enum.take(ws_headers, 2), 400, nil}
        ] do
      wire = handshake(port, path, headers, argument != nil)
      assert wire =~ "HTTP/1.1 #{status} "
      assert String.downcase(wire) =~ "content-language: fr\r\n"
      assert String.downcase(wire) =~ "vary: accept-language\r\n"

      if argument != nil do
        # GET leaves the hint in the raw arguments: case folding cannot remove its leading
        # underscore, and a declared parameter's camel-cased wire name cannot start with one.
        response = conn(:get, path) |> call(App)
        assert response.status == 200

        assert %{"data" => %{"name" => "en", "id" => ^argument}} =
                 Jason.decode!(response.resp_body)

        assert [_, body] = Regex.run(~r/data: (\{.*\})\n\n/, wire)
        assert %{"data" => %{"name" => "fr", "id" => ^argument}} = Jason.decode!(body)
      end
    end
  end

  defp handshake(port, path, headers, frame?) do
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

    try do
      lines = ["GET #{path} HTTP/1.1", "host: localhost", "accept-language: en" | headers]
      :ok = :gen_tcp.send(socket, Enum.join(lines, "\r\n") <> "\r\n\r\n")
      recv_until(socket, "", if(frame?, do: "\n\n", else: "\r\n\r\n"))
    after
      :gen_tcp.close(socket)
    end
  end

  defp recv_until(socket, bytes, delimiter) do
    if String.contains?(bytes, delimiter) do
      bytes
    else
      {:ok, more} = :gen_tcp.recv(socket, 0, 3_000)
      recv_until(socket, bytes <> more, delimiter)
    end
  end

  defp paging_request("GET", field, value),
    do: conn(:get, @query <> "?" <> URI.encode_query(%{field => value}))

  defp paging_request("QUERY", field, value),
    do: conn("QUERY", @query, Jason.encode!(%{"paging" => %{field => value}}))

  defp assert_malformed_query(response) do
    assert response.status == 400
    assert %{"reason" => "malformedRequest"} = finding = finding(response)
    refute Map.has_key?(finding, "reasonDetail")
    refute Map.has_key?(finding, "messageArguments")
  end

  defp post(app, body) do
    conn(:post, @command, body)
    |> put_req_header("content-type", "application/json")
    |> put_req_header("accept-language", "fr")
    |> put_resp_header("cache-control", "public")
    |> put_resp_header("vary", "Origin")
    |> call(app)
  end

  defp call(conn, app), do: Cratis.Arc.Plug.call(conn, Cratis.Arc.Plug.init(application: app))

  defp finding(conn),
    do: conn.resp_body |> Jason.decode!() |> Map.fetch!("validationResults") |> List.first()
end
