# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.MixProject do
  use Mix.Project

  @version Path.join(__DIR__, "VERSION")
           |> File.read!()
           |> String.trim()
  @source_url "https://github.com/Cratis/Arc.Elixir"

  def project do
    [
      app: :cratis_arc,
      version: @version,
      elixir: "~> 1.18",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      # Test fixtures define protocol implementations inside test modules, so protocols must
      # not be consolidated before ExUnit loads `test/**/*_test.exs`.
      consolidate_protocols: Mix.env() != :test,
      # Specs are `*_test.exs` (the older ones) or any script in a `for_*` folder (the BDD layout, with no
      # `_test` suffix); `given/` holds shared contexts the specs load themselves.
      test_load_filters: [
        &String.ends_with?(&1, "_test.exs"),
        &(String.contains?(&1, "/for_") and not String.contains?(&1, "/given/"))
      ],
      test_ignore_filters: [&String.contains?(&1, "/given/")],
      deps: deps(),
      description:
        "Opinionated CQRS application framework for Phoenix and Plug on Cratis Chronicle, with model-bound commands and queries, validation, authorization, observable queries and opt-in TypeScript proxy generation",
      package: package(),
      source_url: @source_url,
      homepage_url: "https://www.cratis.io/arc/",
      docs: docs()
    ]
  end

  def application do
    [extra_applications: [:logger, ex_unit: :optional]]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      chronicle_dependency(),
      {:jason, "~> 1.4"},
      {:plug, "~> 1.16"},
      {:websock, "~> 0.5"},
      {:websock_adapter, "~> 0.5"},
      {:telemetry, "~> 1.0"},
      {:phoenix, "~> 1.7", optional: true},
      {:phoenix_html, "~> 4.0", optional: true},
      {:phoenix_pubsub, "~> 2.1", optional: true},
      {:phoenix_live_view, "~> 1.0", optional: true},
      {:bandit, "~> 1.5", only: [:dev, :test]},
      {:lazy_html, ">= 0.1.0", only: :test},
      {:igniter, "~> 0.6", optional: true},
      {:ex_doc, ">= 0.0.0", only: :dev, runtime: false}
    ]
  end

  # CRATIS_CHRONICLE_PATH points at a local Chronicle.Elixir checkout, to build against an
  # unreleased client before it is on Hex.
  defp chronicle_dependency do
    case System.get_env("CRATIS_CHRONICLE_PATH") do
      nil -> {:cratis_chronicle, "~> 5.6"}
      path -> {:cratis_chronicle, path: path, override: true}
    end
  end

  defp package do
    [
      name: "cratis_arc",
      licenses: ["MIT"],
      links: %{
        "GitHub" => @source_url,
        "Arc" => "https://github.com/Cratis/Arc",
        "Chronicle" => "https://github.com/Cratis/Chronicle",
        "Documentation" => "https://www.cratis.io/arc/",
        "Cratis" => "https://www.cratis.io"
      },
      maintainers: ["Cratis"],
      files: ~w(
        lib
        priv/event_model
        mix.exs
        README.md
        VERSION
        .formatter.exs
      )
    ]
  end

  defp docs do
    [
      main: "Cratis.Arc",
      extras: ["README.md"],
      groups_for_modules: [
        Authoring: [
          Cratis.Arc.Command,
          Cratis.Arc.ReadModel,
          Cratis.Arc.Schema,
          Cratis.Arc.Validation,
          Cratis.Arc.ValidationResult
        ],
        Runtime: [
          Cratis.Arc.Application,
          Cratis.Arc.Context,
          Cratis.Arc.Principal,
          Cratis.Arc.Pipeline,
          Cratis.Arc.Notifier
        ],
        Hosting: [
          Cratis.Arc.Plug,
          Cratis.Arc.Plug.Hub,
          Cratis.Arc.Plug.SinglePage,
          Cratis.Arc.Authentication
        ],
        Rehearsals: [
          Cratis.Arc.Rehearsals,
          Cratis.Arc.Rehearsals.Rehearsal,
          Cratis.Arc.Rehearsals.Gates,
          Cratis.Arc.Rehearsals.Overrides,
          Cratis.Arc.Rehearsals.Context,
          Cratis.Arc.Rehearsals.Resolver,
          Cratis.Arc.Rehearsals.Configuration,
          Cratis.Arc.Switching,
          Cratis.Arc.Switching.Policy,
          Cratis.Arc.Switching.GatesPolicy,
          Cratis.Arc.Audit,
          Cratis.Arc.Audit.Record,
          Cratis.Arc.Audit.Logging,
          Cratis.Arc.Audit.Telemetry,
          Cratis.Arc.Audit.Chronicle,
          Cratis.Arc.Chronicle.Rehearsals,
          Cratis.Arc.Branches,
          Cratis.Arc.Branches.BranchCannotStartInABranch
        ],
        "Audit events": [~r/^Cratis\.Arc\.Audit\.Events\./],
        Phoenix: [Cratis.Arc.LiveView, Cratis.Arc.LiveView.Form],
        "Proxy generation": [Cratis.Arc.ProxyGenerator],
        Testing: [Cratis.Arc.Test]
      ]
    ]
  end
end
