# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.CallerIdentity do
  @moduledoc """
  Query parameters filled from the authenticated caller, never from the request.

  Declare one with a `{:caller_identity, part}` type in the `:params` of a query:

      query :my_orders, params: [user_id: {:caller_identity, :id}] do
        {:ok, orders_of(user_id)}
      end

    * `{:caller_identity, :id}` - the `sub` claim of the principal
    * `{:caller_identity, :user_name}` - the `preferred_username` claim, falling back to the
      principal's name

  The parameter is not a request argument: it is left out of the query's `params`, so it is not
  bound or validated, and it is absent from generated proxies and the structure. A request
  value under its name (any casing, snake_case or camelCase) is silently dropped before filters,
  policies and the query see the arguments. A caller without a usable identity (anonymous, not
  authenticated, or a missing or blank claim) is not authorized (HTTP 403), before any argument
  or paging validation, and the query does not run.

  The value is read from the principal authorization used, never from the `actor` of an on-behalf
  session, and `Id` reads `sub` only, never `principal.id`.
  """

  alias Cratis.Arc.{Context, Naming, Principal}

  @parts [:id, :user_name]

  # Keys the host itself reads from a request; a caller-identity parameter may not shadow them.
  @reserved ~w(page pagesize sortby sortdirection waitforfirstresult waitforfirstresulttimeout
               ui-culture _cratisuiculture)

  @type part :: :id | :user_name

  @doc false
  @spec parts() :: [part()]
  def parts, do: @parts

  @doc false
  @spec reserved?(atom() | String.t()) :: boolean()
  def reserved?(name),
    do: String.downcase(to_string(name)) in @reserved or wire(name) in @reserved

  @doc false
  @spec wire(atom() | String.t()) :: String.t()
  def wire(name), do: name |> Naming.camel() |> String.downcase()

  @doc false
  # The tenant query parameter is configuration, so it is checked when the application registers.
  @spec validate_tenancy!([Cratis.Arc.Descriptor.t()], keyword()) :: :ok
  def validate_tenancy!(descriptors, config) do
    options = Cratis.Arc.Tenancy.options(config)

    if options[:resolver] == :query do
      tenant = options[:query_parameter] |> to_string() |> String.downcase()

      for %{kind: :read_model, queries: queries} = descriptor <- descriptors,
          query <- queries,
          {name, _part} <- query.caller_identity || [],
          wire(name) == tenant or String.downcase(to_string(name)) == tenant do
        raise ArgumentError,
              "#{inspect(descriptor.module)}: query #{inspect(query.name)} caller-identity " <>
                "parameter #{inspect(name)} collides with the tenant query parameter " <>
                "#{inspect(options[:query_parameter])} Arc reads from the request"
      end
    end

    :ok
  end

  @doc "Whether the query declares a caller-identity parameter."
  @spec declared?(Cratis.Arc.Descriptor.Query.t()) :: boolean()
  def declared?(%{caller_identity: [_ | _]}), do: true
  def declared?(_query), do: false

  @doc """
  Removes every request argument that names a caller-identity parameter of `query`, compared
  case-insensitively and by both the declared and the camelCase name.
  """
  @spec strip(Cratis.Arc.Descriptor.Query.t(), map()) :: map()
  def strip(%{caller_identity: [_ | _] = declared}, args) when is_map(args) do
    names =
      Enum.flat_map(declared, fn {name, _part} ->
        [String.downcase(to_string(name)), wire(name)]
      end)

    Map.reject(args, fn {key, _} -> String.downcase(to_string(key)) in names end)
  end

  def strip(_query, args), do: args

  @doc """
  Resolves the caller-identity values for `ctx`: `{:ok, %{name => value}}`, or `:error` when the
  caller has no usable identity.
  """
  @spec resolve(Cratis.Arc.Descriptor.Query.t(), Context.t()) ::
          {:ok, %{atom() => String.t()}} | :error
  def resolve(query, %Context{principal: principal}), do: resolve_principal(query, principal)

  @doc "As `resolve/2`, for a principal that is not in a context yet."
  @spec resolve_principal(Cratis.Arc.Descriptor.Query.t(), Principal.t()) ::
          {:ok, %{atom() => String.t()}} | :error
  def resolve_principal(%{caller_identity: declared}, principal) do
    Enum.reduce_while(declared, {:ok, %{}}, fn {name, part}, {:ok, acc} ->
      case value(principal, part) do
        nil -> {:halt, :error}
        value -> {:cont, {:ok, Map.put(acc, name, value)}}
      end
    end)
  end

  @doc "Whether the caller of `ctx` may run `query`, as far as caller identity goes."
  @spec identified?(Cratis.Arc.Descriptor.Query.t(), Context.t()) :: boolean()
  def identified?(query, ctx), do: identified_principal?(query, ctx.principal)

  @doc "Whether `principal` may run `query`, as far as caller identity goes."
  @spec identified_principal?(Cratis.Arc.Descriptor.Query.t(), Principal.t()) :: boolean()
  def identified_principal?(query, principal),
    do: not declared?(query) or resolve_principal(query, principal) != :error

  defp value(%Principal{authenticated?: true} = principal, :id), do: claim(principal, "sub")

  defp value(%Principal{authenticated?: true} = principal, :user_name),
    do: claim(principal, "preferred_username") || clean(principal.name)

  defp value(_principal, _part), do: nil

  defp claim(%Principal{claims: claims}, type) when is_map(claims) do
    case Map.get(claims, type) do
      [first | _] -> clean(first)
      other -> clean(other)
    end
  end

  defp claim(_principal, _type), do: nil

  defp clean(value) when is_binary(value) do
    # Blank counts as missing; a present value is injected exactly as the claim carries it, so two
    # different subjects ("alice" and " alice ") never become the same caller.
    if String.trim(value) == "", do: nil, else: value
  end

  defp clean(_value), do: nil
end
