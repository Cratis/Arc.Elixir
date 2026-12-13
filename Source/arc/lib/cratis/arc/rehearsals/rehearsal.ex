# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.Rehearsals.Rehearsal do
  @moduledoc """
  A rehearsal the application declares.

    * `:name` and `:description`
    * `:grants` - the audiences every caller holds in it
    * `:suspends` - the module, feature or slice paths suspended in it
    * `:availability` - who it is available to: the gate expression of its `available:` declaration (the
      same words as `available` on a command), or `nil`
    * `:authorization` - the authorization requirement of its `authorize:` declaration, or `nil`
    * `:overrides` - who may override availability inside it, a `Cratis.Arc.Rehearsals.Overrides`
    * `:allow_merge` - whether Chronicle may merge it into production (`chronicle: [allow_merge: true]`);
      `false` by default
  """

  alias Cratis.Arc.Rehearsals.Overrides

  defstruct name: nil,
            description: "",
            grants: [],
            suspends: [],
            availability: nil,
            authorization: nil,
            overrides: %Overrides{},
            allow_merge: false

  @type t :: %__MODULE__{
          name: String.t(),
          description: String.t(),
          grants: [String.t()],
          suspends: [String.t()],
          availability: map() | nil,
          authorization: Cratis.Arc.Authorization.requirement() | nil,
          overrides: Overrides.t(),
          allow_merge: boolean()
        }

  @doc "The name used in physical names (`~staging`): the name in lowercase."
  @spec physical_name(t()) :: String.t()
  def physical_name(%__MODULE__{name: name}), do: String.downcase(name)

  @doc "Whether a name names this rehearsal, without regard to case."
  @spec matches?(t(), String.t() | nil) :: boolean()
  def matches?(%__MODULE__{name: name}, other) when is_binary(other),
    do: String.downcase(name) == String.downcase(other)

  def matches?(%__MODULE__{}, _other), do: false

  @doc "Whether the rehearsal declares who may select it: availability, authorization or both."
  @spec gated?(t()) :: boolean()
  def gated?(%__MODULE__{availability: nil, authorization: nil}), do: false
  def gated?(%__MODULE__{}), do: true

  @doc """
  The rehearsal as `GET /.cratis/rehearsals` lists it, with whether the caller may select it: `"selectable"`,
  `"not-available"` or `"forbidden"`.
  """
  @spec to_wire(t(), String.t()) :: map()
  def to_wire(%__MODULE__{} = rehearsal, access) do
    %{
      "name" => rehearsal.name,
      "description" => rehearsal.description,
      "grants" => rehearsal.grants,
      "suspends" => rehearsal.suspends,
      "access" => access
    }
  end
end
