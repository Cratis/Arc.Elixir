# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.Principal do
  @moduledoc """
  The authenticated caller of a command or query.

  Built by a `Cratis.Arc.Authentication` handler from whatever your application already uses to
  authenticate (`phx.gen.auth`, a token plug, a reverse proxy). Arc never invents a second
  authentication system.
  """

  defstruct id: nil, name: nil, authenticated?: false, roles: [], claims: %{}, actor: nil

  @type t :: %__MODULE__{
          id: String.t() | nil,
          name: String.t() | nil,
          authenticated?: boolean(),
          roles: [String.t()],
          claims: %{optional(String.t()) => String.t() | [String.t()]},
          actor: t() | nil
        }

  @doc """
  Whether another identity is acting on behalf of this principal.

  In an on-behalf session the principal is the represented user (who decides what the request may
  do) and `actor` is who is actually acting. `roles` never include the actor's roles.
  """
  @spec acted_on_behalf_of?(t()) :: boolean()
  def acted_on_behalf_of?(%__MODULE__{actor: actor}), do: actor != nil

  @doc "The identity acting on behalf of this principal, or `nil`."
  @spec actor(t()) :: t() | nil
  def actor(%__MODULE__{actor: actor}), do: actor

  @doc "The anonymous principal."
  @spec anonymous() :: t()
  def anonymous, do: %__MODULE__{}

  @doc "Builds an authenticated principal."
  @spec new(String.t(), String.t(), keyword()) :: t()
  def new(id, name, opts \\ []) do
    %__MODULE__{
      id: id,
      name: name,
      authenticated?: true,
      roles: Keyword.get(opts, :roles, []),
      claims: Keyword.get(opts, :claims, %{})
    }
  end

  @doc "Whether the principal has at least one of the given roles. Malformed roles grant none."
  @spec in_any_role?(t(), [String.t()]) :: boolean()
  def in_any_role?(%__MODULE__{roles: roles}, wanted) do
    binary_role_list?(roles) and Enum.any?(wanted, &(&1 in roles))
  end

  defp binary_role_list?([]), do: true
  defp binary_role_list?([role | rest]) when is_binary(role), do: binary_role_list?(rest)
  defp binary_role_list?(_other), do: false
end
