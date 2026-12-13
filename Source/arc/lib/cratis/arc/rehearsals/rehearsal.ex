# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.Rehearsals.Rehearsal do
  @moduledoc """
  A rehearsal the application declares: its name, what it is for, the audiences every caller holds in it
  (`grants`) and the module, feature or slice paths suspended in it (`suspends`).
  """

  defstruct name: nil, description: "", grants: [], suspends: []

  @type t :: %__MODULE__{
          name: String.t(),
          description: String.t(),
          grants: [String.t()],
          suspends: [String.t()]
        }

  @doc "The name used in physical names (`~staging`): the name in lowercase."
  @spec physical_name(t()) :: String.t()
  def physical_name(%__MODULE__{name: name}), do: String.downcase(name)

  @doc "Whether a name names this rehearsal, without regard to case."
  @spec matches?(t(), String.t() | nil) :: boolean()
  def matches?(%__MODULE__{name: name}, other) when is_binary(other),
    do: String.downcase(name) == String.downcase(other)

  def matches?(%__MODULE__{}, _other), do: false

  @doc "The rehearsal as `GET /.cratis/rehearsals` lists it."
  @spec to_wire(t()) :: map()
  def to_wire(%__MODULE__{} = rehearsal) do
    %{
      "name" => rehearsal.name,
      "description" => rehearsal.description,
      "grants" => rehearsal.grants,
      "suspends" => rehearsal.suspends
    }
  end
end
