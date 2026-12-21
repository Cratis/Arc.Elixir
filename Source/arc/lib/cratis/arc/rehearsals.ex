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
            available: [for: "Rehearsers"],
            authorize: :rehearsal_users,
            overrides: [permission: :narrow, available: [for: "Testers"], authorize: :rehearsal_users],
            grants: ["Preview"],
            suspends: ["Payments/Settlement"],
            chronicle: [allow_merge: false]
          ]
        ]

  A name starts with a letter, followed by up to 31 letters, digits or dashes. It is unique without regard to
  case, and `Production` and `Main` are reserved. An invalid name raises `Cratis.Arc.Rehearsals.InvalidName`
  and a second rehearsal with the same name `Cratis.Arc.Rehearsals.Duplicate`, when the application starts.

  | Key | Meaning |
  | --- | --- |
  | `:description` | What it is for |
  | `:available` | Who it is available to: the words of `available` on a command (`for:`, `not:`, `with:`, `when:`), evaluated over the caller's production audiences |
  | `:authorize` | The policy a caller must satisfy: a name in `policies:`, `:authenticated` or `roles:`/`policy:` as on a command |
  | `:overrides` | Who may override availability inside it: `permission:` (`:narrow` or `:widen`) with its own `available:` and `authorize:` |
  | `:grants` | The audiences every caller holds in it (its preset) |
  | `:suspends` | The module, feature or slice paths suspended in it (its preset) |
  | `:chronicle` | `allow_merge: true` lets Chronicle merge it into production; off by default |

  Outside a development host a rehearsal that declares neither `:available` nor `:authorize` cannot be selected,
  and the gates are described in `Cratis.Arc.Rehearsals.Gates`. A policy, audience or block the application
  does not have, or an unknown key, makes the application refuse to start.

  ## Selecting one

  A request asks for a rehearsal with the `x-cratis-rehearsal` header. Arc resolves it once per request, after
  authentication, for commands, queries, `/.cratis` routes, the hubs and their streams:

    * behind AuthProxy (signed forwarded identity enabled) only what a verified v3 proof covers
    * on a development host, the header as sent
    * on any other host, the header when the switching settings allow rehearsal switching and the caller passes
      the rehearsal's gates, see `Cratis.Arc.Switching`

  A request that asks for a rehearsal it may not use is refused with `403` and the body
  `{"refusal": "not-available" | "forbidden" | "not-permitted" | "switching-not-allowed" | "undeclared" | "not-proven"}`, never
  run in production instead. `x-cratis-branch` is never read: only code enters a branch, see
  `Cratis.Arc.Branches`.

  Code reads the rehearsal from the context: `Cratis.Arc.Rehearsals.name(ctx)`. Work outside a request enters
  one with `Cratis.Arc.context(MyApp.Arc, rehearsal: "Staging")`.
  """

  alias Cratis.Arc.Rehearsals.{Context, Duplicate, Gates, InvalidName, Overrides, Rehearsal}

  @rehearsal_header "x-cratis-rehearsal"
  @expected_rehearsal_header "x-cratis-expected-rehearsal"
  @branch_header "x-cratis-branch"
  @overrides_header "x-cratis-availability-overrides"
  @permission_header "x-cratis-availability-override-permission"
  @reserved ["Production", "Main"]

  @doc "The header a request asks for a rehearsal with."
  @spec rehearsal_header() :: String.t()
  def rehearsal_header, do: @rehearsal_header

  @doc "The header a request states its expected rehearsal with, without selecting it."
  @spec expected_rehearsal_header() :: String.t()
  def expected_rehearsal_header, do: @expected_rehearsal_header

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
  `:description`, `:grants`, `:suspends`, `:available`, `:authorize`, `:overrides` and `:chronicle`. Returns
  them sorted by name.

  `opts` are what the declarations are checked against: `:policies` (the `policies:` of the application) and
  `:availability` (its availability definition, `nil` when it has none). A declaration naming a policy, an
  audience or a block the application does not have raises `ArgumentError`.
  """
  @spec build!([keyword() | map()] | nil, keyword()) :: [Rehearsal.t()]
  def build!(declarations, opts \\ [])
  def build!(nil, _opts), do: []

  def build!(declarations, opts) when is_list(declarations) do
    declarations
    |> Enum.map(&declare!(&1, opts))
    |> Enum.reduce(%{}, fn rehearsal, acc ->
      key = String.downcase(rehearsal.name)
      if Map.has_key?(acc, key), do: raise(Duplicate, name: rehearsal.name)
      Map.put(acc, key, rehearsal)
    end)
    |> Map.values()
    |> Enum.sort_by(& &1.name)
  end

  @keys [
    :name,
    :description,
    :grants,
    :suspends,
    :available,
    :authorize,
    :overrides,
    :chronicle
  ]

  defp declare!(declaration, opts) when is_list(declaration) or is_map(declaration) do
    declaration = Map.new(declaration)
    name = declaration |> Map.get(:name) |> name_of()
    unless valid_name?(name), do: raise(InvalidName, name: name)
    unknown!(name, declaration, @keys, "")

    %Rehearsal{
      name: name,
      description: to_string(Map.get(declaration, :description) || ""),
      grants: clean(Map.get(declaration, :grants, []), & &1),
      suspends: clean(Map.get(declaration, :suspends, []), &String.trim(&1, "/")),
      availability: Gates.availability!(name, Map.get(declaration, :available), opts),
      authorization: Gates.authorization!(name, Map.get(declaration, :authorize), opts),
      overrides: overrides!(name, Map.get(declaration, :overrides), opts),
      allow_merge: allow_merge!(name, Map.get(declaration, :chronicle))
    }
  end

  defp declare!(other, _opts), do: raise(InvalidName, name: inspect(other))

  defp overrides!(_name, nil, _opts), do: %Overrides{}

  defp overrides!(name, declaration, opts) when is_list(declaration) or is_map(declaration) do
    declaration = Map.new(declaration)
    unknown!(name, declaration, [:permission, :available, :authorize], "overrides ")

    permission =
      case Map.get(declaration, :permission) do
        permission when permission in [:narrow, :widen] ->
          permission

        permission when permission in ["narrow", "widen"] ->
          String.to_existing_atom(permission)

        _other ->
          raise ArgumentError,
                "The overrides of the rehearsal '#{name}' need a permission: :narrow or :widen"
      end

    %Overrides{
      permission: permission,
      availability: Gates.availability!(name, Map.get(declaration, :available), opts),
      authorization: Gates.authorization!(name, Map.get(declaration, :authorize), opts)
    }
  end

  defp overrides!(name, other, _opts),
    do:
      raise(
        ArgumentError,
        "The overrides of the rehearsal '#{name}' are a keyword list, got #{inspect(other)}"
      )

  defp allow_merge!(_name, nil), do: false

  defp allow_merge!(name, chronicle) when is_list(chronicle) or is_map(chronicle) do
    chronicle = Map.new(chronicle)
    unknown!(name, chronicle, [:allow_merge], "chronicle ")
    Map.get(chronicle, :allow_merge, false) == true
  end

  defp allow_merge!(name, other),
    do:
      raise(
        ArgumentError,
        "The chronicle settings of the rehearsal '#{name}' are a keyword list, got #{inspect(other)}"
      )

  defp unknown!(name, declaration, keys, what) do
    case Map.keys(declaration) -- keys do
      [] ->
        :ok

      [key | _] ->
        raise ArgumentError,
              "The rehearsal '#{name}' declares the unknown #{what}key #{inspect(key)}; expected one of #{inspect(keys)}"
    end
  end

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

  @typedoc """
  Why a request was refused the rehearsal it asked for:

    * `:malformed` - the header was sent more than once, or names no possible rehearsal
    * `:undeclared` - the application does not declare it
    * `:not_proven` - behind AuthProxy, no v3 forwarded identity proof covers it
    * `:switching_not_allowed` - the application does not allow rehearsal switching
    * `:not_available` - the rehearsal is not available to the caller (ask the operator)
    * `:forbidden` - the caller does not satisfy its authorization (ask the application owner)
    * `:not_permitted` - the caller holds none of the application's `rehearsal_roles`
  """
  @type refusal ::
          :malformed
          | :undeclared
          | :not_proven
          | :switching_not_allowed
          | :not_available
          | :forbidden
          | :not_permitted

  @doc """
  The wire form of a refusal, as the `403` body `{"refusal": ...}` carries it. A malformed header is reported as
  `undeclared`: such a name cannot be declared.
  """
  @spec refusal_to_wire(refusal()) :: String.t()
  def refusal_to_wire(:not_available), do: "not-available"
  def refusal_to_wire(:switching_not_allowed), do: "switching-not-allowed"
  def refusal_to_wire(:not_proven), do: "not-proven"
  def refusal_to_wire(:not_permitted), do: "not-permitted"
  def refusal_to_wire(refusal) when refusal in [:undeclared, :malformed], do: "undeclared"
  def refusal_to_wire(_forbidden), do: "forbidden"

  @doc "The wire form of whether a caller may select a rehearsal: `selectable`, `not-available` or `forbidden`."
  @spec access_to_wire(Cratis.Arc.Rehearsals.Gates.access()) :: String.t()
  def access_to_wire(:selectable), do: "selectable"
  def access_to_wire(:not_available), do: "not-available"
  def access_to_wire(_forbidden), do: "forbidden"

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
  What a reactor handling an event runs in: the rehearsal the event was appended in, from its
  `Cratis.Chronicle.Events.EventContext` (`:rehearsal`, or the namespace when the kernel did not report it).
  A rehearsal the application no longer declares still runs as that rehearsal, with production's configuration
  and availability. An event of production, or of a branch of production, runs in production; the branch itself
  is entered by `Cratis.Arc.context/2`, see `Cratis.Arc.Branches`.
  """
  @spec of_event(module(), map()) :: Context.t()
  def of_event(app, %{} = event_context), do: running_as(app, event_rehearsal(event_context))

  @doc """
  What work Chronicle recorded in a rehearsal runs in, by the rehearsal's name (any case): the declared
  rehearsal, or a rehearsal the application no longer declares as itself, entered in code. `nil` is production.
  """
  @spec running_as(module(), String.t() | nil) :: Context.t()
  def running_as(_app, nil), do: Context.production()

  def running_as(app, name) when is_binary(name) do
    rehearsal =
      case fetch(app, name) do
        {:ok, rehearsal} -> rehearsal
        :error -> %Rehearsal{name: name}
      end

    %Context{rehearsal: rehearsal, trust: :scope}
  end

  @doc false
  @spec event_rehearsal(map()) :: String.t() | nil
  def event_rehearsal(%{} = event_context) do
    case Map.get(event_context, :rehearsal) do
      name when is_binary(name) and name != "" ->
        name

      _none ->
        Cratis.Arc.Chronicle.Rehearsals.rehearsal_of(Map.get(event_context, :namespace))
    end
  end

  @doc """
  Whether the application runs on a development host, where rehearsals and overrides are accepted as sent and
  user switching is possible. This requires `development_host: true`, regardless of the Mix environment.
  """
  @spec development?(module()) :: boolean()
  def development?(app) do
    Cratis.Arc.Application.state(app).config[:development_host] == true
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
