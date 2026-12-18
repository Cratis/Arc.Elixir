# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.Identity.Context do
  @moduledoc """
  The input of an identity details provider: the authenticated caller.

    * `:id` - the identity identifier from the identity provider, `"unknown"` when absent
    * `:name` - the display name
    * `:claims` - `{type, value}` string pairs from the authenticated principal, including a
      `{"role", role}` pair per role
    * `:principal` - the full `Cratis.Arc.Principal`
    * `:application` and `:tenant` - the Arc application and the tenant of the request, so a
      provider can read tenant-scoped data. `context/1` turns them into a `Cratis.Arc.Context`
  """

  @enforce_keys [:id, :name]
  defstruct [:id, :name, :principal, :application, :tenant, claims: []]

  @type t :: %__MODULE__{
          id: String.t(),
          name: String.t(),
          claims: [{String.t(), String.t()}],
          principal: Cratis.Arc.Principal.t() | nil,
          application: module() | nil,
          tenant: String.t() | nil
        }

  @doc """
  A `Cratis.Arc.Context` for the caller: the application, principal and tenant of the identity request,
  for example to read a profile with `Cratis.Arc.MongoDB`.
  """
  @spec context(t()) :: Cratis.Arc.Context.t()
  def context(%__MODULE__{} = identity) do
    Cratis.Arc.context(identity.application,
      principal: identity.principal,
      tenant: identity.tenant
    )
  end
end

defmodule Cratis.Arc.Identity.Details do
  @moduledoc """
  The result of an identity details provider, when it needs more than `{:ok, details}`:
  whether the user may enter the application at all, the details to show, and any additional
  display-only roles. These roles appear only in a successful identity result, not in the principal.
  """

  defstruct authorized?: true, details: %{}, roles: []

  @type t :: %__MODULE__{authorized?: boolean(), details: term(), roles: [String.t() | nil] | nil}
end

defmodule Cratis.Arc.Identity.Result do
  @moduledoc """
  The resolved identity, as served from `/.cratis/me`.
  """

  defstruct id: nil, name: nil, roles: [], details: %{}, authenticated?: false, authorized?: false

  @type t :: %__MODULE__{
          id: String.t() | nil,
          name: String.t() | nil,
          roles: [String.t()],
          details: term(),
          authenticated?: boolean(),
          authorized?: boolean()
        }

  @doc "The result for a caller who is not signed in."
  @spec unauthenticated() :: t()
  def unauthenticated, do: %__MODULE__{}

  @doc "The HTTP status the identity contract maps this result to."
  @spec status(t()) :: 200 | 401 | 403
  def status(%__MODULE__{authenticated?: false}), do: 401
  def status(%__MODULE__{authorized?: false}), do: 403
  def status(%__MODULE__{}), do: 200

  @doc "Converts the result to the `/.cratis/me` body."
  @spec to_wire(t()) :: map()
  def to_wire(%__MODULE__{} = result) do
    %{
      "id" => result.id,
      "name" => result.name,
      "isAuthenticated" => result.authenticated?,
      "isAuthorized" => result.authorized?,
      "roles" => result.roles,
      "details" => Cratis.Arc.Wire.encode(result.details)
    }
  end
end

defmodule Cratis.Arc.Identity.Provider do
  @moduledoc """
  Supplies the application-specific details of the signed-in user.

  `details/1` runs on every identity request, with a fresh `Cratis.Arc.Identity.Context`. Cache expensive
  lookups inside it. It may return:

    * `{:ok, details}` - the user may enter; `details` is a map or a `Cratis.Arc.Schema` struct
    * `{:unauthorized, details}` - the user is authenticated but may not use the application (403)
    * a `Cratis.Arc.Identity.Details` struct, which may also include display-only roles

  Use `use Cratis.Arc.Identity.Provider, details: MyApp.Details` to declare the details type; Arc
  discovers the provider from its application modules. At most one provider may exist per
  application, or name one explicitly with the `identity_details:` option.
  """

  @callback details(Cratis.Arc.Identity.Context.t()) ::
              {:ok, term()} | {:unauthorized, term()} | Cratis.Arc.Identity.Details.t()

  @doc false
  defmacro __using__(opts) do
    details = Keyword.get(opts, :details)

    quote do
      @behaviour Cratis.Arc.Identity.Provider
      def __arc_details__, do: unquote(details)
    end
  end
end

defmodule Cratis.Arc.Identity.User do
  @moduledoc """
  A development user, as listed by `/.cratis/users` for tools such as Lens.

  The wire shape matches the other Arc implementations: a `microsoftIdentity` client principal
  and application `details`.
  """

  defstruct identity_provider: "dev",
            user_id: nil,
            user_details: nil,
            roles: [],
            claims: [],
            details: %{}

  @type t :: %__MODULE__{
          identity_provider: String.t(),
          user_id: String.t(),
          user_details: String.t(),
          roles: [String.t()],
          claims: [{String.t(), String.t()}],
          details: term()
        }

  @doc false
  @spec to_wire(t()) :: map()
  def to_wire(%__MODULE__{} = user) do
    %{
      "microsoftIdentity" => %{
        "identityProvider" => user.identity_provider,
        "userId" => user.user_id,
        "userDetails" => user.user_details,
        "userRoles" => user.roles,
        "claims" =>
          Enum.map(user.claims, fn {type, value} -> %{"typ" => type, "val" => value} end)
      },
      "details" => Cratis.Arc.Wire.encode(user.details)
    }
  end
end

defmodule Cratis.Arc.Identity.Tenant do
  @moduledoc "A development tenant, as listed by `/.cratis/tenants`."

  @enforce_keys [:id, :name]
  defstruct [:id, :name]

  @type t :: %__MODULE__{id: String.t(), name: String.t()}
end

defmodule Cratis.Arc.Identity.UsersProvider do
  @moduledoc """
  Lists the development users a tool such as Lens offers to sign in as.

  Implement it in a development-only module; Arc discovers it. It is not authentication:
  a user list is not proof of identity or membership.
  """

  @callback users() :: [Cratis.Arc.Identity.User.t()]
end

defmodule Cratis.Arc.Identity.TenantsProvider do
  @moduledoc """
  Lists the tenants a tool such as Lens offers to select.

  This is a development seam, unrelated to how a request's tenant is resolved.
  """

  @callback tenants() :: [Cratis.Arc.Identity.Tenant.t()]
end

defmodule Cratis.Arc.Identity do
  @moduledoc """
  The identity the frontend shows: who the caller is, their roles, and application-specific details.

  Authentication establishes a `Cratis.Arc.Principal`; identity enrichment turns it into what the UI
  needs. The two are separate on purpose: identity is presentation data and **never** an
  authorization decision. Commands and queries are protected by `authorize`, not by what this
  module returns.

  The frontend reads it from `GET /.cratis/me`; LiveView reads it with
  `Cratis.Arc.LiveView.assign_identity/2`. Both call `resolve/2`, so they cannot disagree.

  ## Providing details

  Implement `Cratis.Arc.Identity.Provider` and Arc discovers it:

      defmodule MyApp.IdentityDetails do
        use Cratis.Arc.Identity.Provider, details: MyApp.Identity.Details

        @impl true
        def details(%Cratis.Arc.Identity.Context{id: id}) do
          {:ok, %MyApp.Identity.Details{display_name: MyApp.Accounts.display_name(id)}}
        end
      end

  `details:` names a `Cratis.Arc.Schema` module. It is what `/.cratis/identity-details/schema` describes
  and what proxy generation turns into a typed TypeScript class for `useIdentity`.

  ## The three outcomes

    * not authenticated - `GET /.cratis/me` answers 401
    * authenticated but the provider returned `{:unauthorized, details}` - 403
    * otherwise - 200 with `{id, name, isAuthenticated, isAuthorized, roles, details}`
  """

  alias Cratis.Arc.Identity.{Context, Details, Result}
  alias Cratis.Arc.Principal

  @doc """
  Resolves the identity of `principal` by running the application's identity provider.

  Returns a `Cratis.Arc.Identity.Result`. With no provider configured the details are an empty map.
  The `:tenant` option is the tenant of the request, given to the provider.
  """
  @spec resolve(module(), Principal.t(), keyword()) :: Result.t()
  def resolve(application, principal, opts \\ [])

  def resolve(_application, %Principal{authenticated?: false}, _opts),
    do: Result.unauthenticated()

  def resolve(application, %Principal{} = principal, opts) do
    context = %Context{
      id: principal.id || "unknown",
      name: principal.name || "",
      claims: claims(principal),
      principal: principal,
      application: application,
      tenant: Keyword.get(opts, :tenant)
    }

    %Details{authorized?: authorized?, details: details, roles: roles} =
      case provider(application) do
        nil -> %Details{}
        provider -> normalize(provider.details(context))
      end

    %Result{
      id: context.id,
      name: context.name,
      roles: if(authorized?, do: display_roles(principal.roles, roles), else: principal.roles),
      details: details,
      authenticated?: true,
      authorized?: authorized?
    }
  end

  @doc "The identity provider module of `application`, or `nil`."
  @spec provider(module()) :: module() | nil
  def provider(application), do: Cratis.Arc.Application.state(application).identity_provider

  defp normalize({:ok, details}), do: %Details{details: details}
  defp normalize({:unauthorized, details}), do: %Details{authorized?: false, details: details}
  defp normalize(%Details{} = details), do: details

  defp display_roles(principal_roles, details_roles) do
    (principal_roles ++ (details_roles || []))
    |> Enum.reject(&(is_nil(&1) or String.trim(&1) == ""))
    |> Enum.uniq()
    # .NET ordinal order compares UTF-16 code units, not UTF-8 bytes.
    |> Enum.sort_by(&:unicode.characters_to_binary(&1, :utf8, {:utf16, :big}))
  end

  defp claims(%Principal{} = principal) do
    claim_pairs =
      Enum.map(principal.claims, fn {type, value} -> {to_string(type), claim_value(value)} end)

    role_pairs = Enum.map(principal.roles, &{"role", &1})
    claim_pairs ++ role_pairs
  end

  defp claim_value(value) when is_binary(value), do: value
  defp claim_value(value), do: to_string(value)
end
