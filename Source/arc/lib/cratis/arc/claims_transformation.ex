# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.
defmodule Cratis.Arc.ClaimsTransformation do
  @moduledoc """
  Enriches the authenticated principal before anything uses it.

  An authentication handler (`Cratis.Arc.Authentication`) says who the caller is: the first handler that
  recognizes the request decides, and handlers do not combine. A claims transformation is what the
  application adds on top of that, whichever handler authenticated the caller: the roles it keeps in its
  own store, a tenant, a claim derived from another. It is the counterpart of ASP.NET Core's
  `IClaimsTransformation` and of the claims transformation of Arc for .NET, TypeScript, Go, Python and Kotlin.

      defmodule MyApp.Claims do
        @behaviour Cratis.Arc.ClaimsTransformation

        @impl true
        def transform(principal, _conn) do
          {:ok, %{principal | claims: Map.put(principal.claims, "department", MyApp.Directory.department(principal.id))}}
        end
      end

      config :my_app, MyApp.Arc, claims_transformations: [MyApp.Claims]

  ## When it runs

    * once per request, after a handler authenticated the caller, so the command or query, `/.cratis/me`
      and the authorization checks all see the same principal. It never runs for an anonymous caller or
      after a handler refused the request
    * in a LiveView, once when the socket mounts, on the request that opened it (see `Cratis.Arc.LiveView`).
      A principal your `principal:` resolver builds is yours and is not transformed
    * in the order of `claims_transformations:`, each receiving what the one before returned. Then the
      `roles_providers:` run (see `Cratis.Arc.RolesProvider`)

  ## What it returns

    * `{:ok, principal}` - the principal to use. It must still be authenticated
    * `{:error, reason}` - the principal could not be completed. The request is refused as not
      authenticated (401) and nothing is cached: Arc does not guess a principal with fewer roles. The reason
      is logged

  Raising is not caught: it is a 500, like any other failure in your code.

  Arc calls a transformation once per request and does not cache what it returns. A transformation that
  reads a slow source decides for itself how fresh the answer must be.
  """

  require Logger

  alias Cratis.Arc.Principal

  @callback transform(Principal.t(), Plug.Conn.t()) :: {:ok, Principal.t()} | {:error, term()}

  @doc false
  @spec transform_principal(Principal.t(), Plug.Conn.t(), keyword()) ::
          {:ok, Principal.t()} | :failed
  def transform_principal(%Principal{} = principal, conn, config) do
    steps =
      Enum.map(List.wrap(config[:claims_transformations]), &{&1, :transform}) ++
        Enum.map(List.wrap(config[:roles_providers]), &{&1, :roles})

    Enum.reduce_while(steps, {:ok, principal}, fn {module, kind}, {:ok, current} ->
      case run(kind, module, current, conn) do
        {:ok, next} ->
          {:cont, {:ok, next}}

        {:error, reason} ->
          Logger.warning(
            "#{inspect(module)} could not complete the principal: #{inspect(reason)}"
          )

          {:halt, :failed}
      end
    end)
  end

  defp run(:transform, module, principal, conn) do
    case module.transform(principal, conn) do
      {:ok, %Principal{authenticated?: true} = next} -> {:ok, next}
      {:ok, other} -> {:error, {:not_an_authenticated_principal, other}}
      {:error, _reason} = error -> error
    end
  end

  defp run(:roles, module, principal, conn) do
    case module.roles(principal, conn) do
      {:ok, roles} when is_list(roles) -> merge(principal, roles)
      {:error, _reason} = error -> error
      other -> {:error, {:not_roles, other}}
    end
  end

  defp merge(principal, roles) do
    if Enum.all?(roles, &is_binary/1),
      do: {:ok, %{principal | roles: Enum.uniq(principal.roles ++ roles)}},
      else: {:error, {:not_roles, roles}}
  end
end

defmodule Cratis.Arc.RolesProvider do
  @moduledoc """
  Supplies the roles of an authenticated principal from the application's own source.

  The credential says who the caller is and may carry roles of its own (forwarded claims, a token). The
  roles an application actually grants are its own business: a membership, an access projection, a
  directory. A roles provider returns them, and Arc **adds** them to the roles the principal already has,
  without duplicates. Nothing the credential said is removed.

      defmodule MyApp.Roles do
        @behaviour Cratis.Arc.RolesProvider

        @impl true
        def roles(principal, _conn), do: {:ok, MyApp.Access.roles_of(principal.id)}
      end

      config :my_app, MyApp.Arc, roles_providers: [MyApp.Roles]

  A roles provider is a claims transformation that only adds roles (see `Cratis.Arc.ClaimsTransformation`),
  so it runs at the same moments: once per request after authentication, and once when a LiveView
  socket mounts. Providers run in order, after the `claims_transformations:`, and each sees the roles the
  ones before added.

    * `{:ok, roles}` - role names, which are strings
    * `{:error, reason}` - the roles could not be determined. The request is refused as not authenticated
      (401) rather than continuing with fewer roles than the caller has

  Arc does not cache what a provider returns. Read from a source that is cheap to ask (a read model or
  an in-memory projection), and let the source say when roles change.
  """

  @callback roles(Cratis.Arc.Principal.t(), Plug.Conn.t()) ::
              {:ok, [String.t()]} | {:error, term()}
end
