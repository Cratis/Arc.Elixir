# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.MongoDB.NamingPolicy do
  @moduledoc """
  How documents and collections are named.

  A naming policy turns the name of a struct field into the name of a document member, and a
  document module into the name of its collection. Configure it once, before writing data: changing
  it does not rename existing members or collections.

      config :my_app, MyApp.Arc,
        mongodb: [naming_policy: :camel_case]

  The built-in policies are

    * `:none` (default) - members as defined: field `display_name` is stored as `"display_name"`
    * `:camel_case` - `"displayName"`, matching the names of the wire format
    * `:snake_case` - `"display_name"`

  A collection is named for its document module **in the plural**, as Arc on .NET does (its default
  `pluralizeReadModels` is true): `MyApp.Books.Book` lives in `"Books"` with `:none`, in
  `"books"` with `:camel_case` and `:snake_case`, and `Family` in `"Families"`. See
  `Cratis.Arc.MongoDB.Pluralizer`. Say `{:camel_case, pluralize: false}` (likewise for the others) for the
  singular, or `collection:` on one document for an exceptional name.

  or a module implementing this behaviour. The `id` field is always stored as `_id`.
  """

  @doc "The name of a document member for a struct field."
  @callback property_name(field :: String.t()) :: String.t()

  @doc "The name of the collection for a document module."
  @callback collection_name(document :: module()) :: String.t()

  @doc false
  @spec resolve(atom() | module()) :: module()
  def resolve(:none), do: Cratis.Arc.MongoDB.NamingPolicy.None
  def resolve(:camel_case), do: Cratis.Arc.MongoDB.NamingPolicy.CamelCase
  def resolve(:snake_case), do: Cratis.Arc.MongoDB.NamingPolicy.SnakeCase
  def resolve(nil), do: Cratis.Arc.MongoDB.NamingPolicy.None

  def resolve({policy, opts})
      when policy in [:none, :camel_case, :snake_case] and is_list(opts) do
    case Keyword.get(opts, :pluralize, true) do
      true ->
        resolve(policy)

      false ->
        Module.concat(
          Cratis.Arc.MongoDB.NamingPolicy.Singular,
          policy |> Atom.to_string() |> Macro.camelize()
        )
    end
  end

  def resolve(module) when is_atom(module), do: module

  @doc false
  @spec type_name(module()) :: String.t()
  def type_name(module), do: module |> Module.split() |> List.last()
end

defmodule Cratis.Arc.MongoDB.NamingPolicy.None do
  @moduledoc "Members as defined, collections in the plural."
  @behaviour Cratis.Arc.MongoDB.NamingPolicy

  @impl true
  def property_name(name), do: name

  @impl true
  def collection_name(module),
    do:
      module
      |> Cratis.Arc.MongoDB.NamingPolicy.type_name()
      |> Cratis.Arc.MongoDB.Pluralizer.pluralize()
end

defmodule Cratis.Arc.MongoDB.NamingPolicy.CamelCase do
  @moduledoc "`camelCase` members and collections, collections in the plural."
  @behaviour Cratis.Arc.MongoDB.NamingPolicy

  @impl true
  def property_name(name), do: Cratis.Arc.Naming.camel(name)

  @impl true
  def collection_name(module), do: collection_name(module, true)

  @doc false
  @spec collection_name(module(), boolean()) :: String.t()
  def collection_name(module, pluralize?) do
    name = Cratis.Arc.MongoDB.NamingPolicy.type_name(module)
    name = if pluralize?, do: Cratis.Arc.MongoDB.Pluralizer.pluralize(name), else: name

    # Fundamentals' ToCamelCase only lowercases an initial capital not followed by another capital.
    Regex.replace(~r/\A\p{Lu}(?!\p{Lu})/u, name, &String.downcase/1)
  end
end

defmodule Cratis.Arc.MongoDB.NamingPolicy.SnakeCase do
  @moduledoc "`snake_case` members and collections, collections in the plural."
  @behaviour Cratis.Arc.MongoDB.NamingPolicy

  @impl true
  def property_name(name), do: Macro.underscore(name)

  @impl true
  def collection_name(module),
    do:
      module
      |> Cratis.Arc.MongoDB.NamingPolicy.type_name()
      |> Cratis.Arc.MongoDB.Pluralizer.pluralize()
      |> Macro.underscore()
end

defmodule Cratis.Arc.MongoDB.NamingPolicy.Singular.None do
  @moduledoc "Members as defined, collections in the singular."
  @behaviour Cratis.Arc.MongoDB.NamingPolicy

  @impl true
  def property_name(name), do: Cratis.Arc.MongoDB.NamingPolicy.None.property_name(name)

  @impl true
  def collection_name(module), do: Cratis.Arc.MongoDB.NamingPolicy.type_name(module)
end

defmodule Cratis.Arc.MongoDB.NamingPolicy.Singular.CamelCase do
  @moduledoc "`camelCase` members and collections, collections in the singular."
  @behaviour Cratis.Arc.MongoDB.NamingPolicy

  @impl true
  def property_name(name), do: Cratis.Arc.MongoDB.NamingPolicy.CamelCase.property_name(name)

  @impl true
  def collection_name(module),
    do: Cratis.Arc.MongoDB.NamingPolicy.CamelCase.collection_name(module, false)
end

defmodule Cratis.Arc.MongoDB.NamingPolicy.Singular.SnakeCase do
  @moduledoc "`snake_case` members and collections, collections in the singular."
  @behaviour Cratis.Arc.MongoDB.NamingPolicy

  @impl true
  def property_name(name), do: Cratis.Arc.MongoDB.NamingPolicy.SnakeCase.property_name(name)

  @impl true
  def collection_name(module),
    do: module |> Cratis.Arc.MongoDB.NamingPolicy.type_name() |> Macro.underscore()
end
