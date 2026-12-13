# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.Rehearsals do
  @moduledoc """
  Rehearsals: a stage inside the production deployment where an authorized caller tries things out, with its
  own configuration and availability. The application declares them, a caller selects one per request, and
  every request runs in production unless it asks for a rehearsal.

      config :my_app, MyApp.Arc,
        rehearsals: [
          [
            name: "Staging",
            description: "Against partners' test systems",
            grants: ["Preview"],
            suspends: ["Payments/Settlement"]
          ]
        ]

  A name starts with a letter, followed by up to 31 letters, digits or dashes. It is unique without regard to
  case, and `Production` and `Main` are reserved. An invalid name raises `Cratis.Arc.Rehearsals.InvalidName`
  and a second rehearsal with the same name `Cratis.Arc.Rehearsals.Duplicate`, when the application starts.

  ## Selecting one

  A request asks for a rehearsal with the `x-cratis-rehearsal` header. Arc resolves it once per request, after
  authentication, for commands, queries, `/.cratis` routes, the hubs and their streams:

    * behind AuthProxy (signed forwarded identity enabled) only what a verified v3 proof covers
    * on a development host, the header as sent
    * on any other host, the header when the switching settings allow rehearsal switching and the switching
      policy allows the caller, see `Cratis.Arc.Switching`

  A request that asks for a rehearsal it may not use is refused with `403 Forbidden`, never run in production
  instead. `x-cratis-branch` is never read.

  Code reads the rehearsal from the context: `Cratis.Arc.Rehearsals.name(ctx)`. Work outside a request enters
  one with `Cratis.Arc.context(MyApp.Arc, rehearsal: "Staging")`.
  """

  alias Cratis.Arc.Rehearsals.{Context, Duplicate, InvalidName, Rehearsal}

  @rehearsal_header "x-cratis-rehearsal"
  @branch_header "x-cratis-branch"
  @overrides_header "x-cratis-availability-overrides"
  @permission_header "x-cratis-availability-override-permission"
  @reserved ["Production", "Main"]

  @doc "The header a request asks for a rehearsal with."
  @spec rehearsal_header() :: String.t()
  def rehearsal_header, do: @rehearsal_header

  @doc "The branch header, which Arc never accepts from a caller."
  @spec branch_header() :: String.t()
  def branch_header, do: @branch_header

  @doc "The header carrying the availability overrides of a request."
  @spec overrides_header() :: String.t()
  def overrides_header, do: @overrides_header

  @doc "The header AuthProxy writes the confirmed override permission in, covered by the v3 proof."
  @spec permission_header() :: String.t()
  def permission_header, do: @permission_header

  @doc "The names no rehearsal can have."
  @spec reserved() :: [String.t()]
  def reserved, do: @reserved

  @doc "Whether a string can name a rehearsal."
  @spec valid_name?(term()) :: boolean()
  def valid_name?(name) when is_binary(name) do
    Regex.match?(~r/\A[A-Za-z][A-Za-z0-9-]{0,31}\z/, name) and
      String.downcase(name) not in Enum.map(@reserved, &String.downcase/1)
  end

  def valid_name?(_name), do: false

  @doc """
  Builds the declared rehearsals from the `:rehearsals` option: a list of keyword lists or maps with `:name`,
  `:description`, `:grants` and `:suspends`. Returns them sorted by name.
  """
  @spec build!([keyword() | map()] | nil) :: [Rehearsal.t()]
  def build!(nil), do: []

  def build!(declarations) when is_list(declarations) do
    declarations
    |> Enum.map(&declare!/1)
    |> Enum.reduce(%{}, fn rehearsal, acc ->
      key = String.downcase(rehearsal.name)
      if Map.has_key?(acc, key), do: raise(Duplicate, name: rehearsal.name)
      Map.put(acc, key, rehearsal)
    end)
    |> Map.values()
    |> Enum.sort_by(& &1.name)
  end

  defp declare!(declaration) when is_list(declaration) or is_map(declaration) do
    declaration = Map.new(declaration)
    name = declaration |> Map.get(:name) |> name_of()
    unless valid_name?(name), do: raise(InvalidName, name: name)

    %Rehearsal{
      name: name,
      description: to_string(Map.get(declaration, :description) || ""),
      grants: clean(Map.get(declaration, :grants, []), & &1),
      suspends: clean(Map.get(declaration, :suspends, []), &String.trim(&1, "/"))
    }
  end

  defp declare!(other), do: raise(InvalidName, name: inspect(other))

  defp name_of(name) when is_atom(name) and name not in [nil, true, false],
    do: Atom.to_string(name)

  defp name_of(name), do: name

  defp clean(values, shape) do
    values
    |> List.wrap()
    |> Enum.map(&to_string/1)
    |> Enum.map(&String.trim/1)
    |> Enum.map(shape)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  @doc "The rehearsals an application declares, sorted by name."
  @spec all(module()) :: [Rehearsal.t()]
  def all(app), do: Map.get(Cratis.Arc.Application.state(app), :rehearsals, [])

  @doc "Finds a declared rehearsal by name, without regard to case."
  @spec fetch(module() | [Rehearsal.t()], String.t() | nil) :: {:ok, Rehearsal.t()} | :error
  def fetch(rehearsals, name) when is_list(rehearsals) do
    case Enum.find(rehearsals, &Rehearsal.matches?(&1, name)) do
      nil -> :error
      rehearsal -> {:ok, rehearsal}
    end
  end

  def fetch(app, name) when is_atom(app), do: fetch(all(app), name)

  @doc "What a context runs in: a `Cratis.Arc.Rehearsals.Context`."
  @spec current(Cratis.Arc.Context.t()) :: Context.t()
  def current(%Cratis.Arc.Context{rehearsal: %Context{} = context}), do: context
  def current(%Cratis.Arc.Context{}), do: Context.production()

  @doc "The name of the rehearsal a context runs in, or `nil` for production."
  @spec name(Cratis.Arc.Context.t()) :: String.t() | nil
  def name(ctx), do: ctx |> current() |> Context.name()

  @doc """
  Enters a declared rehearsal outside a request, for a reactor handling an event of a rehearsal or a job.
  Raises `ArgumentError` when the application does not declare it. `nil` is production.
  """
  @spec enter(module(), String.t() | nil) :: Context.t()
  def enter(_app, nil), do: Context.production()

  def enter(app, name) do
    case fetch(app, name) do
      {:ok, rehearsal} ->
        %Context{rehearsal: rehearsal, trust: :scope}

      :error ->
        raise ArgumentError, "#{inspect(app)} does not declare the rehearsal #{inspect(name)}"
    end
  end

  @doc """
  Whether the application runs on a development host, where rehearsals and overrides are accepted as sent and
  user switching is possible. The `:development_host` option decides: `:auto` (default) under Mix in `:dev`,
  `true` or `false` outright. A release is never a development host unless told so.
  """
  @spec development?(module()) :: boolean()
  def development?(app) do
    case Keyword.get(Cratis.Arc.Application.state(app).config, :development_host, :auto) do
      :auto -> Code.ensure_loaded?(Mix) and function_exported?(Mix, :env, 0) and Mix.env() == :dev
      value -> value == true
    end
  end
end

defmodule Cratis.Arc.Rehearsals.InvalidName do
  @moduledoc "Raised when a rehearsal is declared with a name that cannot name a rehearsal."
  defexception [:name]

  @impl true
  def message(%{name: name}),
    do:
      "'#{name}' cannot name a rehearsal. A name starts with a letter, followed by up to 31 letters, digits or dashes, " <>
        "and is not one of #{Enum.join(Cratis.Arc.Rehearsals.reserved(), ", ")}."
end

defmodule Cratis.Arc.Rehearsals.Duplicate do
  @moduledoc "Raised when a rehearsal is declared more than once."
  defexception [:name]

  @impl true
  def message(%{name: name}),
    do:
      "The rehearsal '#{name}' is declared more than once. Rehearsal names are unique without regard to case."
end
