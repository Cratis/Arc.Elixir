# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.Switching do
  @moduledoc """
  What callers may switch: the tenant, the rehearsal and availability. Switching is off by default, so
  production is safe until the application opens it.

      config :my_app, MyApp.Arc,
        switching: [allow_rehearsal_switching: true]

  | Option | Default | Meaning |
  | --- | --- | --- |
  | `:allow_tenant_switching` | `false` | Callers may switch between the tenants they belong to (reported by `/.cratis/me`) |
  | `:allow_rehearsal_switching` | `false` | Callers may select a declared rehearsal, as far as its gates let them |
  | `:policy` | `Cratis.Arc.Switching.GatesPolicy` | The `Cratis.Arc.Switching.Policy` deciding per caller and rehearsal |

  Who may select a rehearsal, and who may override availability inside it, is declared on the rehearsal (see
  `Cratis.Arc.Rehearsals`): `available:`, `authorize:` and `overrides:`. The application lock,
  `:allow_rehearsal_switching`, is checked before the policy is asked. Behind AuthProxy its operator lock must be
  open as well. Outside a development host availability overrides apply only inside a rehearsal that declares
  `overrides:`: production always runs as declared.

  The options `:rehearsal_roles`, `:override_roles` and `:override_permission` are removed; the application refuses
  to start with them.
  """

  require Logger

  alias Cratis.Arc.Availability.Overrides
  alias Cratis.Arc.{Context, Principal, Rehearsals}
  alias Cratis.Arc.Rehearsals.Rehearsal

  @defaults [
    allow_tenant_switching: false,
    allow_rehearsal_switching: false,
    policy: Cratis.Arc.Switching.GatesPolicy
  ]

  @removed [:rehearsal_roles, :override_roles, :override_permission]

  @typedoc "Why a caller may not select a rehearsal."
  @type refusal :: :switching_not_allowed | :not_available | :forbidden

  @doc "The switching options of an application, with the defaults filled in."
  @spec options(module()) :: keyword()
  def options(app) do
    configured = Keyword.get(Cratis.Arc.Application.state(app).config, :switching) || []
    Keyword.merge(@defaults, configured)
  end

  @doc false
  @spec validate!(keyword()) :: :ok
  def validate!(config) do
    switching = Keyword.get(config, :switching) || []

    case Enum.filter(@removed, &Keyword.has_key?(switching, &1)) do
      [] ->
        :ok

      removed ->
        raise ArgumentError,
              "The switching options #{Enum.map_join(removed, ", ", &inspect/1)} are removed. Declare who may select a " <>
                "rehearsal and who may override availability inside it on the rehearsal: `available:`, `authorize:` and `overrides:`"
    end
  end

  @doc """
  Whether the application offers rehearsal selection at all. Only then is `GET /.cratis/rehearsals/selectable`
  served.
  """
  @spec offered?(module()) :: boolean()
  def offered?(app), do: options(app)[:allow_rehearsal_switching] == true

  @doc """
  The caller as the switching policy sees it: a production context of `app` with the caller's principal and
  tenant. The gates are decided in production, so nothing they read sees the rehearsal being decided.
  """
  @spec caller(module(), Principal.t(), String.t() | nil) :: Context.t()
  def caller(app, %Principal{} = principal, tenant),
    do: Cratis.Arc.context(app, principal: principal, tenant: tenant)

  @doc "The caller of a context, in production."
  @spec caller(Context.t()) :: Context.t()
  def caller(%Context{application: app, principal: principal, tenant: tenant}),
    do: caller(app, principal, tenant)

  @doc """
  Why the caller may not select a rehearsal, or `nil` when it may. The application lock is checked first
  (`:switching_not_allowed`, open on a development host), then the policy (`:not_available` or `:forbidden`).
  """
  @spec refusal_for(module(), Context.t(), Rehearsal.t()) :: refusal() | nil
  def refusal_for(app, %Context{} = caller, %Rehearsal{} = rehearsal) do
    if not Rehearsals.development?(app) and options(app)[:allow_rehearsal_switching] != true do
      :switching_not_allowed
    else
      case policy_access(app, caller, rehearsal) do
        :selectable -> nil
        :not_available -> :not_available
        _forbidden -> :forbidden
      end
    end
  end

  @doc """
  Whether the caller may select a rehearsal: `:selectable`, `:not_available` or `:forbidden` (also when the
  application lock is closed).
  """
  @spec access_to(module(), Context.t(), Rehearsal.t()) :: Cratis.Arc.Rehearsals.Gates.access()
  def access_to(app, caller, rehearsal) do
    case refusal_for(app, caller, rehearsal) do
      nil -> :selectable
      :not_available -> :not_available
      _refused -> :forbidden
    end
  end

  @doc "How far the caller may override availability inside a rehearsal."
  @spec override_permission(module(), Context.t(), Rehearsal.t()) :: Overrides.permission()
  def override_permission(app, %Context{} = caller, %Rehearsal{} = rehearsal) do
    case options(app)[:policy].override_permission(caller, rehearsal) do
      permission when permission in [:none, :narrow, :widen] -> permission
      _other -> :none
    end
  rescue
    exception ->
      Logger.error(
        "The switching policy failed deciding the override permission in '#{rehearsal.name}'; the caller gets none: " <>
          Exception.message(exception)
      )

      :none
  end

  defp policy_access(app, caller, rehearsal) do
    options(app)[:policy].access_to(caller, rehearsal)
  rescue
    exception ->
      Logger.error(
        "The switching policy failed deciding the rehearsal '#{rehearsal.name}'; the caller was refused: " <>
          Exception.message(exception)
      )

      :forbidden
  end

  @doc """
  What a caller may select, as `GET /.cratis/rehearsals/selectable` answers it:
  `%{"rehearsals" => [names], "overridePermission" => "none" | "narrow" | "widen"}`.

  `requested` is the rehearsal the confirmation asks about. Without one the override permission is `none`. With
  one, it is the permission inside that rehearsal, and `"refusal"` says why the caller may not select it:
  `"switching-not-allowed"`, `"not-available"`, `"forbidden"` or `"undeclared"`.
  """
  @spec selectable(module(), Context.t(), String.t() | nil) :: map()
  def selectable(app, %Context{} = caller, requested \\ nil) do
    refusals = Map.new(Rehearsals.all(app), &{&1.name, refusal_for(app, caller, &1)})

    rehearsals =
      for rehearsal <- Rehearsals.all(app), refusals[rehearsal.name] == nil, do: rehearsal.name

    answer = %{"rehearsals" => rehearsals, "overridePermission" => "none"}

    requested = if is_binary(requested), do: String.trim(requested), else: nil

    cond do
      requested in [nil, ""] ->
        answer

      not Rehearsals.valid_name?(requested) or Rehearsals.fetch(app, requested) == :error ->
        Map.put(answer, "refusal", Rehearsals.refusal_to_wire(:undeclared))

      true ->
        {:ok, rehearsal} = Rehearsals.fetch(app, requested)

        case refusals[rehearsal.name] do
          nil ->
            permission = override_permission(app, caller, rehearsal)
            %{answer | "overridePermission" => Overrides.permission_to_wire(permission)}

          refusal ->
            Map.put(answer, "refusal", Rehearsals.refusal_to_wire(refusal))
        end
    end
  end

  @doc """
  What a caller can switch, as `GET /.cratis/me` reports it: `%{"tenant", "rehearsal", "user", "overrides"}`
  with `selectable`, `fixed` or `not-allowed`, and the override permission the request runs with (`current`):
  `none` in production outside a development host.
  """
  @spec describe(module(), Context.t(), Rehearsals.Context.t()) :: map()
  def describe(app, %Context{} = caller, %Rehearsals.Context{} = current) do
    development? = Rehearsals.development?(app)
    options = options(app)
    declared? = Rehearsals.all(app) != []

    tenant =
      if development? or options[:allow_tenant_switching] == true,
        do: "selectable",
        else: "fixed"

    {rehearsal, overrides} =
      if development? do
        {if(declared?, do: "selectable", else: "fixed"), :widen}
      else
        rehearsal =
          cond do
            not declared? -> "fixed"
            selectable(app, caller)["rehearsals"] != [] -> "selectable"
            true -> "not-allowed"
          end

        {rehearsal, if(current.rehearsal != nil, do: current.permission, else: :none)}
      end

    %{
      "tenant" => tenant,
      "rehearsal" => rehearsal,
      "user" => if(development?, do: "selectable", else: "fixed"),
      "overrides" => Overrides.permission_to_wire(overrides)
    }
  end
end

defmodule Cratis.Arc.Switching.Policy do
  @moduledoc """
  Decides per caller and rehearsal whether it may select the rehearsal and how far it may override availability
  inside it. Configure your own with `switching: [policy: MyApp.SwitchingPolicy]` for a decision the gates of a
  rehearsal cannot express. The application lock (`:allow_rehearsal_switching`) is checked before the policy is
  asked; a development host is the policy's own decision.

  `caller` is the caller in production: a `Cratis.Arc.Context` with its application, principal and tenant
  (`Cratis.Arc.Switching.caller/3`). A policy that raises refuses the caller.
  """

  @callback access_to(
              caller :: Cratis.Arc.Context.t(),
              rehearsal :: Cratis.Arc.Rehearsals.Rehearsal.t()
            ) ::
              Cratis.Arc.Rehearsals.Gates.access()

  @callback override_permission(
              caller :: Cratis.Arc.Context.t(),
              rehearsal :: Cratis.Arc.Rehearsals.Rehearsal.t()
            ) :: Cratis.Arc.Availability.Overrides.permission()
end

defmodule Cratis.Arc.Switching.GatesPolicy do
  @moduledoc """
  The default switching policy: decides the gates a rehearsal declares, availability first, then authorization
  (`Cratis.Arc.Rehearsals.Gates`).

    * A caller may select a rehearsal when it is authenticated, the rehearsal is available to it (`available:`)
      and it satisfies the rehearsal's authorization (`authorize:`). A rehearsal that declares neither cannot be
      selected.
    * Inside a rehearsal, a caller gets the permission of its `overrides:` when it passes the gates declared
      there. A rehearsal without `overrides:` gives nobody a permission.
    * A development host is open: every rehearsal is selectable and every caller may widen.
  """

  @behaviour Cratis.Arc.Switching.Policy

  alias Cratis.Arc.Rehearsals
  alias Cratis.Arc.Rehearsals.Gates

  @impl true
  def access_to(caller, rehearsal) do
    if Rehearsals.development?(caller.application),
      do: :selectable,
      else: Gates.decide(caller, rehearsal.availability, rehearsal.authorization, rehearsal)
  end

  @impl true
  def override_permission(caller, rehearsal) do
    overrides = rehearsal.overrides

    cond do
      Rehearsals.development?(caller.application) ->
        :widen

      overrides.permission == :none ->
        :none

      Gates.decide(caller, overrides.availability, overrides.authorization, rehearsal) ==
          :selectable ->
        overrides.permission

      true ->
        :none
    end
  end
end
