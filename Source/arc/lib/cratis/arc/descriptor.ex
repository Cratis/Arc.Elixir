# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.Descriptor do
  @moduledoc """
  Compile-time metadata of a command or a read model, exposed as `__arc__/0` on the artifact.

  Discovery reads descriptors from compiled modules; there is no runtime reflection over source.
  """

  defmodule Query do
    @moduledoc "Metadata of one query on a read model."
    defstruct [
      :name,
      :doc,
      :params,
      :watch,
      :topics,
      :http_method,
      :route,
      :availability,
      caller_identity: [],
      many?: true,
      observable?: false,
      authorization: %{roles: [], policy: nil, allow_anonymous: false, authenticated?: false}
    ]
  end

  defstruct [
    :kind,
    :module,
    :name,
    :id,
    :route_name,
    :namespace,
    :doc,
    :fields,
    :response,
    :key,
    :model,
    :queries,
    :availability,
    consumes: [],
    authorization: %{roles: [], policy: nil, allow_anonymous: false, authenticated?: false}
  ]

  @type t :: %__MODULE__{}

  @doc """
  The name to show for an artifact: its declared `id:` in the configured style, or, when it declared
  none, the last segment of its module name.
  """
  @spec display_name(t(), Cratis.Arc.Naming.display_style()) :: String.t()
  def display_name(descriptor, style \\ :pascal_case)

  def display_name(%__MODULE__{id: id}, style) when is_binary(id),
    do: Cratis.Arc.Naming.display(id, style)

  def display_name(%__MODULE__{name: name}, style) do
    case style do
      :pascal_case -> name
      :as_declared -> name
      other -> Cratis.Arc.Naming.display(Cratis.Arc.Naming.kebab(name), other)
    end
  end

  @doc "The fully qualified name of a query: the container module plus the PascalCase function name."
  @spec query_name(t(), Query.t()) :: String.t()
  def query_name(%__MODULE__{module: module}, %Query{name: name}),
    do: "#{inspect(module)}.#{Cratis.Arc.Naming.pascal(name)}"

  @doc """
  The conventional route of a command, built from `route_prefix`, the namespace segments after
  `segments_to_skip`, and the kebab-cased command name.
  """
  @spec command_route(t(), keyword()) :: String.t()
  def command_route(%__MODULE__{} = descriptor, opts \\ []),
    do: route(descriptor, descriptor.route_name || descriptor.name, opts)

  @doc "The conventional route of a query."
  @spec query_route(t(), Query.t(), keyword()) :: String.t()
  def query_route(descriptor, query, opts \\ [])
  def query_route(%__MODULE__{}, %Query{route: route}, _opts) when is_binary(route), do: route

  def query_route(%__MODULE__{} = descriptor, %Query{name: name}, opts),
    do: route(descriptor, Atom.to_string(name), opts)

  defp route(%__MODULE__{namespace: namespace}, name, opts) do
    prefix = Keyword.get(opts, :route_prefix, "api")
    skip = Keyword.get(opts, :segments_to_skip, 1)

    segments =
      namespace
      |> Enum.drop(skip)
      |> Enum.map(&Cratis.Arc.Naming.kebab/1)
      |> Kernel.++([Cratis.Arc.Naming.kebab(name)])

    "/" <> Enum.join([prefix | segments], "/")
  end

  @doc """
  Resolves the module, feature and slice of an artifact from its namespace segments, with the
  same rules the C# generator uses: fewer than three segments fill the deepest parts first.
  """
  @spec slice_location(t(), integer()) :: {String.t(), String.t(), String.t()}
  def slice_location(%__MODULE__{namespace: namespace}, segments_to_skip) do
    case Enum.drop(namespace, segments_to_skip) do
      [] -> {"", "", ""}
      [a] -> {"", "", a}
      [a, b] -> {"", a, b}
      parts -> {hd(parts), parts |> Enum.slice(1..-2//1) |> Enum.join("."), List.last(parts)}
    end
  end
end
