# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.Rehearsals.Configuration do
  @moduledoc """
  Configuration per rehearsal. A rehearsal often talks to other systems than production, such as a partner's
  sandbox instead of its live API. Its configuration lives beside the production key, under the `:rehearsals`
  key of the same OTP application:

      config :my_app, MyApp.PartnerApi,
        base_url: "https://api.partner.com",
        timeout: 30

      config :my_app, :rehearsals,
        Staging: [
          {MyApp.PartnerApi, base_url: "https://sandbox.partner.com"}
        ]

  The production key is unchanged. A rehearsal always falls back to production: keyword lists and maps are
  merged key by key, so `Staging` uses the sandbox URL and production's timeout, and a rehearsal that sets
  nothing behaves like production. Rehearsal names are matched without regard to case.

  Read the value of the rehearsal a request runs in from its context, of the rehearsal an event was appended in
  from its event context (in a reactor), or of any rehearsal by name:

      Cratis.Arc.Rehearsals.Configuration.get_env(:my_app, MyApp.PartnerApi, ctx)
      Cratis.Arc.Rehearsals.Configuration.get_env(:my_app, MyApp.PartnerApi, event_context)
      Cratis.Arc.Rehearsals.Configuration.get_env(:my_app, MyApp.PartnerApi, "Staging")

  ## What is reported at startup

  List the keys your integrations read in the `:rehearsal_configuration` option of the application. When it
  starts, Arc logs at information level each of them that has no configuration of its own in a declared
  rehearsal and uses production's there. It is information only: falling back to production is often what you
  want.

      config :my_app, MyApp.Arc, rehearsal_configuration: [MyApp.PartnerApi]
  """

  require Logger

  alias Cratis.Arc.Rehearsals
  alias Cratis.Arc.Rehearsals.{Context, Rehearsal}

  @typedoc """
  A rehearsal: its name, a rehearsal context, an Arc context or the `Cratis.Chronicle.Events.EventContext` of an
  event, or `nil` for production.
  """
  @type rehearsal ::
          String.t()
          | Rehearsal.t()
          | Context.t()
          | Cratis.Arc.Context.t()
          | Cratis.Chronicle.Events.EventContext.t()
          | nil

  @doc """
  The value of `key` in the OTP application `otp_app` as `rehearsal` sees it: production's, with the
  rehearsal's own values merged over it. Returns `default` when neither sets the key.
  """
  @spec get_env(atom(), term(), rehearsal(), term()) :: term()
  def get_env(otp_app, key, rehearsal, default \\ nil) do
    case fetch_env(otp_app, key, rehearsal) do
      {:ok, value} -> value
      :error -> default
    end
  end

  @doc "Like `get_env/4`, returning `{:ok, value}` or `:error`."
  @spec fetch_env(atom(), term(), rehearsal()) :: {:ok, term()} | :error
  def fetch_env(otp_app, key, rehearsal) do
    production = Application.fetch_env(otp_app, key)

    case {production, own(otp_app, key, name(rehearsal))} do
      {:error, :error} -> :error
      {{:ok, value}, :error} -> {:ok, value}
      {:error, {:ok, value}} -> {:ok, value}
      {{:ok, base}, {:ok, value}} -> {:ok, merge(base, value)}
    end
  end

  @doc "Like `get_env/4`, raising `ArgumentError` when neither production nor the rehearsal sets the key."
  @spec fetch_env!(atom(), term(), rehearsal()) :: term()
  def fetch_env!(otp_app, key, rehearsal) do
    case fetch_env(otp_app, key, rehearsal) do
      {:ok, value} ->
        value

      :error ->
        raise ArgumentError,
              "#{inspect(otp_app)} has no configuration for #{inspect(key)} in #{name(rehearsal) || "production"}"
    end
  end

  @doc "Whether a rehearsal has configuration of its own for `key`."
  @spec own?(atom(), term(), rehearsal()) :: boolean()
  def own?(otp_app, key, rehearsal), do: own(otp_app, key, name(rehearsal)) != :error

  @doc false
  @spec report(module()) :: :ok
  def report(app) do
    config = Cratis.Arc.Application.state(app).config
    otp_app = config[:otp_app]

    for key <- List.wrap(config[:rehearsal_configuration]),
        rehearsal <- Rehearsals.all(app),
        not own?(otp_app, key, rehearsal.name) do
      Logger.info(
        "#{inspect(key)} has no configuration of its own in the rehearsal '#{rehearsal.name}' and uses production's. " <>
          "Set it under `config #{inspect(otp_app)}, :rehearsals, #{rehearsal.name}: [{#{inspect(key)}, ...}]` to give the rehearsal its own"
      )
    end

    :ok
  end

  defp name(nil), do: nil
  defp name(name) when is_binary(name), do: name
  defp name(%Rehearsal{name: name}), do: name
  defp name(%Context{} = context), do: Context.name(context)
  defp name(%Cratis.Arc.Context{} = ctx), do: Rehearsals.name(ctx)

  defp name(%Cratis.Chronicle.Events.EventContext{} = event),
    do: Rehearsals.event_rehearsal(event)

  defp own(_otp_app, _key, nil), do: :error

  defp own(otp_app, key, name) do
    sections = Application.get_env(otp_app, :rehearsals, [])
    wanted = String.downcase(name)

    case Enum.find(entries(sections), fn {section, _} -> downcase(section) == wanted end) do
      {_section, values} -> lookup(values, key)
      nil -> :error
    end
  end

  defp entries(sections) when is_list(sections) or is_map(sections),
    do: Enum.filter(sections, &match?({_, _}, &1))

  defp entries(_other), do: []

  defp downcase(section) when is_atom(section),
    do: section |> Atom.to_string() |> String.downcase()

  defp downcase(section) when is_binary(section), do: String.downcase(section)
  defp downcase(_section), do: nil

  defp lookup(values, key) when is_map(values), do: Map.fetch(values, key)

  defp lookup(values, key) when is_list(values) do
    case List.keyfind(values, key, 0) do
      {^key, value} -> {:ok, value}
      nil -> :error
    end
  end

  defp lookup(_values, _key), do: :error

  defp merge(base, value) when is_map(base) and is_map(value),
    do: Map.merge(base, value, fn _key, left, right -> merge(left, right) end)

  defp merge(base, value) when is_list(base) and is_list(value) do
    if Keyword.keyword?(base) and Keyword.keyword?(value),
      do: Keyword.merge(base, value, fn _key, left, right -> merge(left, right) end),
      else: value
  end

  defp merge(_base, value), do: value
end
