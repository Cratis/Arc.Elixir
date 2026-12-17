# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.AuthorizationManifest do
  @moduledoc """
  What `GET /.cratis/authorization` answers, in the shape of Arc on .NET: the declared roles, ordered by name, and the roles,
  policies and scopes of every command and query. A role that an operation names without a declaration is in it with an empty
  description. See `Cratis.Arc.Role`.
  """

  alias Cratis.Arc.Role

  @doc "The manifest of an application state, with string keys, ready for JSON."
  @spec build(map()) :: map()
  def build(state) do
    roles = declared(state)

    operations =
      Enum.sort_by(
        for(d <- state.commands, do: operation("Command", inspect(d.module), d.authorization)) ++
          for(
            d <- state.read_models,
            q <- d.queries,
            do: operation("Query", query_name(d, q), q.authorization)
          ),
        &{&1["kind"], &1["name"]}
      )

    referenced =
      for o <- operations, name <- o["roles"], not Map.has_key?(roles, name), into: %{} do
        {name,
         %{name: name, description: "", carries: [], operator_only: false, system_owner: false}}
      end

    %{
      "roles" =>
        roles
        |> Map.merge(referenced)
        |> Enum.sort_by(&elem(&1, 0))
        |> Enum.map(&wire(elem(&1, 1))),
      "operations" => operations
    }
  end

  @doc "The roles an application declares, by name. Declaring one twice with different content raises."
  @spec declared(map()) :: %{String.t() => Role.declaration()}
  def declared(state) do
    declarations =
      Enum.map(state.roles, &Role.declaration/1) ++
        Enum.map(state.config[:roles] || [], &Role.declaration/1)

    Enum.reduce(declarations, %{}, fn declaration, acc ->
      declaration = normalize(declaration)

      case Map.fetch(acc, declaration.name) do
        {:ok, existing} when existing != declaration ->
          raise ArgumentError,
                "The role #{inspect(declaration.name)} is declared more than once with different content."

        _ ->
          Map.put(acc, declaration.name, declaration)
      end
    end)
  end

  defp normalize(%{name: name} = declaration) do
    if String.trim(name) == "", do: raise(ArgumentError, "A declared role has a blank name.")

    if Enum.any?(declaration.carries, &(String.trim(&1) == "")),
      do: raise(ArgumentError, "The role #{inspect(name)} carries a role with a blank name.")

    if name in declaration.carries,
      do: raise(ArgumentError, "The role #{inspect(name)} carries itself.")

    %{declaration | carries: declaration.carries |> Enum.uniq() |> Enum.sort()}
  end

  defp wire(declaration) do
    %{
      "name" => declaration.name,
      "description" => declaration.description,
      "carries" => declaration.carries,
      "operatorOnly" => declaration.operator_only,
      "systemOwner" => declaration.system_owner
    }
  end

  defp query_name(descriptor, query),
    do: inspect(descriptor.module) <> "." <> Cratis.Arc.Naming.pascal(query.name)

  defp operation(kind, name, authorization) do
    %{
      "kind" => kind,
      "name" => name,
      "roles" => authorization.roles |> Enum.uniq() |> Enum.sort(),
      "policies" => if(authorization.policy, do: [to_string(authorization.policy)], else: []),
      "scopes" => [],
      "allowsAnonymous" => authorization.allow_anonymous
    }
  end
end
