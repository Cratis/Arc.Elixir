# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.Switching do
  @moduledoc """
  What callers may switch: the tenant, the rehearsal and availability. Switching is off by default, so
  production is safe until the application opens it.

      config :my_app, MyApp.Arc,
        switching: [
          allow_rehearsal_switching: true,
          rehearsal_roles: ["Tester"],
          override_permission: :narrow
        ]

  | Option | Default | Meaning |
  | --- | --- | --- |
  | `:allow_tenant_switching` | `false` | Callers may switch between the tenants they belong to (reported by `/.cratis/me`) |
  | `:allow_rehearsal_switching` | `false` | Callers may select a declared rehearsal |
  | `:rehearsal_roles` | `[]` | Roles a caller needs to select a rehearsal. Empty lets every authenticated caller select one |
  | `:override_permission` | `:none` | How far callers may override availability: `:none`, `:narrow` (switch off only) or `:widen` |
  | `:override_roles` | `[]` | Roles a caller needs to get `:override_permission`. Empty gives it to every authenticated caller |
  | `:policy` | `Cratis.Arc.Switching.RolesPolicy` | The `Cratis.Arc.Switching.Policy` deciding per caller |

  The application lock, `:allow_rehearsal_switching`, is checked before the policy is asked. Behind AuthProxy
  its operator lock must be open as well.
  """

  alias Cratis.Arc.Availability.Overrides
  alias Cratis.Arc.{Principal, Rehearsals}

  @defaults [
    allow_tenant_switching: false,
    allow_rehearsal_switching: false,
    rehearsal_roles: [],
    override_permission: :none,
    override_roles: [],
    policy: Cratis.Arc.Switching.RolesPolicy
  ]

  @doc "The switching options of an application, with the defaults filled in."
  @spec options(module()) :: keyword()
  def options(app) do
    configured = Keyword.get(Cratis.Arc.Application.state(app).config, :switching) || []
    Keyword.merge(@defaults, configured)
  end

  @doc """
  Whether the application offers selection at all: rehearsal switching or an override permission. Only then is
  `GET /.cratis/rehearsals/selectable` served.
  """
  @spec offered?(module()) :: boolean()
  def offered?(app) do
    options = options(app)
    options[:allow_rehearsal_switching] == true or options[:override_permission] != :none
  end

  @doc "Whether the policy lets a caller select a rehearsal. The application lock is checked first."
  @spec can_select_rehearsal?(module(), Principal.t(), Rehearsals.Rehearsal.t()) :: boolean()
  def can_select_rehearsal?(app, principal, rehearsal) do
    options = options(app)

    options[:allow_rehearsal_switching] == true and
      options[:policy].can_select_rehearsal?(app, principal, rehearsal) == true
  end

  @doc "How far the policy lets a caller override availability."
  @spec override_permission(module(), Principal.t()) :: Overrides.permission()
  def override_permission(app, principal) do
    case options(app)[:policy].override_permission(app, principal) do
      permission when permission in [:none, :narrow, :widen] -> permission
      _other -> :none
    end
  end

  @doc """
  What a caller may select, as `GET /.cratis/rehearsals/selectable` answers it:
  `%{"rehearsals" => [names], "overridePermission" => "none" | "narrow" | "widen"}`.
  """
  @spec selectable(module(), Principal.t()) :: map()
  def selectable(app, %Principal{} = principal) do
    rehearsals =
      if options(app)[:allow_rehearsal_switching] == true and principal.authenticated? do
        for rehearsal <- Rehearsals.all(app),
            can_select_rehearsal?(app, principal, rehearsal),
            do: rehearsal.name
      else
        []
      end

    permission = if principal.authenticated?, do: override_permission(app, principal), else: :none

    %{
      "rehearsals" => rehearsals,
      "overridePermission" => Overrides.permission_to_wire(permission)
    }
  end

  @doc """
  What a caller can switch, as `GET /.cratis/me` reports it: `%{"tenant", "rehearsal", "user", "overrides"}`
  with `selectable`, `fixed` or `not-allowed`, and the override permission.
  """
  @spec describe(module(), Principal.t()) :: map()
  def describe(app, %Principal{} = principal) do
    development? = Rehearsals.development?(app)
    options = options(app)
    declared? = Rehearsals.all(app) != []

    tenant =
      if development? or options[:allow_tenant_switching] == true,
        do: "selectable",
        else: "fixed"

    {rehearsal, overrides} =
      if development? do
        {if(declared?, do: "selectable", else: "fixed"), "widen"}
      else
        selectable = selectable(app, principal)

        rehearsal =
          cond do
            not declared? -> "fixed"
            selectable["rehearsals"] != [] -> "selectable"
            true -> "not-allowed"
          end

        {rehearsal, selectable["overridePermission"]}
      end

    %{
      "tenant" => tenant,
      "rehearsal" => rehearsal,
      "user" => if(development?, do: "selectable", else: "fixed"),
      "overrides" => overrides
    }
  end
end

defmodule Cratis.Arc.Switching.Policy do
  @moduledoc """
  Decides per caller whether it may select a rehearsal and how far it may override availability. Configure your
  own with `switching: [policy: MyApp.SwitchingPolicy]` for a decision the switching options cannot express.
  The application lock (`:allow_rehearsal_switching`) is checked before the policy is asked.
  """

  @callback can_select_rehearsal?(
              app :: module(),
              principal :: Cratis.Arc.Principal.t(),
              rehearsal :: Cratis.Arc.Rehearsals.Rehearsal.t()
            ) :: boolean()

  @callback override_permission(app :: module(), principal :: Cratis.Arc.Principal.t()) ::
              Cratis.Arc.Availability.Overrides.permission()
end

defmodule Cratis.Arc.Switching.RolesPolicy do
  @moduledoc """
  The default switching policy: an authenticated caller in one of `:rehearsal_roles` may select any declared
  rehearsal, and one in `:override_roles` gets `:override_permission`. Empty roles admit every authenticated
  caller; an anonymous caller is never admitted.
  """

  @behaviour Cratis.Arc.Switching.Policy

  alias Cratis.Arc.Principal

  @impl true
  def can_select_rehearsal?(app, principal, _rehearsal) do
    options = Cratis.Arc.Switching.options(app)

    options[:allow_rehearsal_switching] == true and
      in_any_role?(principal, options[:rehearsal_roles])
  end

  @impl true
  def override_permission(app, principal) do
    options = Cratis.Arc.Switching.options(app)

    if in_any_role?(principal, options[:override_roles]),
      do: options[:override_permission],
      else: :none
  end

  defp in_any_role?(%Principal{authenticated?: false}, _roles), do: false

  defp in_any_role?(%Principal{} = principal, roles) do
    case roles |> List.wrap() |> Enum.map(&to_string/1) do
      [] -> true
      wanted -> Principal.in_any_role?(principal, wanted)
    end
  end
end
