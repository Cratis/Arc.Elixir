# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.RehearsalConfigurationTest do
  # The OTP application environment is global, so these specs are not async.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Cratis.Arc.Rehearsals.Configuration

  @app ArcRehearsals.App
  @partner ArcRehearsals.PartnerApi
  @ledger ArcRehearsals.Ledger

  setup do
    previous = Application.get_env(:cratis_arc, @app)

    Application.put_env(:cratis_arc, @partner,
      base_url: "https://api.partner.com",
      timeout: 30,
      retry: [attempts: 3, backoff: 100]
    )

    Application.put_env(:cratis_arc, @ledger, url: "https://ledger")

    Application.put_env(:cratis_arc, :rehearsals,
      Staging: [
        {@partner, base_url: "https://sandbox.partner.com", retry: [attempts: 1]}
      ],
      Sandbox: [{ArcRehearsals.OnlyInSandbox, enabled: true}]
    )

    on_exit(fn ->
      for key <- [@partner, @ledger, :rehearsals], do: Application.delete_env(:cratis_arc, key)

      if previous,
        do: Application.put_env(:cratis_arc, @app, previous),
        else: Application.delete_env(:cratis_arc, @app)

      Cratis.Arc.Application.refresh(@app)
    end)

    :ok
  end

  test "production reads the production key unchanged" do
    assert Configuration.get_env(:cratis_arc, @partner, nil) ==
             Application.get_env(:cratis_arc, @partner)
  end

  test "a rehearsal merges its own values over production's, key by key" do
    config = Configuration.get_env(:cratis_arc, @partner, "Staging")

    assert config[:base_url] == "https://sandbox.partner.com"
    assert config[:timeout] == 30
    assert Enum.sort(config[:retry]) == [attempts: 1, backoff: 100]
  end

  test "rehearsal names are matched without regard to case" do
    assert Configuration.get_env(:cratis_arc, @partner, "staging")[:base_url] ==
             "https://sandbox.partner.com"
  end

  test "a rehearsal that sets nothing behaves like production" do
    assert Configuration.get_env(:cratis_arc, @ledger, "Staging") == [url: "https://ledger"]

    assert Configuration.get_env(:cratis_arc, @partner, "Demo") ==
             Application.get_env(:cratis_arc, @partner)
  end

  test "a value only a rehearsal sets exists only there" do
    assert Configuration.get_env(:cratis_arc, ArcRehearsals.OnlyInSandbox, "Sandbox") == [
             enabled: true
           ]

    assert Configuration.get_env(:cratis_arc, ArcRehearsals.OnlyInSandbox, nil, :none) == :none

    assert_raise ArgumentError,
                 ~r/no configuration for ArcRehearsals.OnlyInSandbox in production/,
                 fn ->
                   Configuration.fetch_env!(:cratis_arc, ArcRehearsals.OnlyInSandbox, nil)
                 end
  end

  test "the rehearsal of a context decides" do
    Application.put_env(:cratis_arc, @app, [])
    start_supervised!({@app, []})

    ctx = Cratis.Arc.context(@app, rehearsal: "Staging")

    assert Configuration.get_env(:cratis_arc, @partner, ctx)[:base_url] ==
             "https://sandbox.partner.com"

    assert Configuration.own?(:cratis_arc, @partner, ctx)
    refute Configuration.own?(:cratis_arc, @ledger, ctx)
  end

  test "the integrations that use production's configuration in a rehearsal are reported at startup" do
    Application.put_env(:cratis_arc, @app, rehearsal_configuration: [@partner, @ledger])
    previous = Logger.level()
    Logger.configure(level: :info)

    log =
      try do
        capture_log([level: :info], fn -> start_supervised!({@app, []}) end)
      after
        Logger.configure(level: previous)
      end

    assert log =~
             "ArcRehearsals.Ledger has no configuration of its own in the rehearsal 'Staging'"

    assert log =~ "ArcRehearsals.Ledger has no configuration of its own in the rehearsal 'Demo'"

    assert log =~
             "ArcRehearsals.PartnerApi has no configuration of its own in the rehearsal 'Demo'"

    refute log =~
             "ArcRehearsals.PartnerApi has no configuration of its own in the rehearsal 'Staging'"
  end
end
