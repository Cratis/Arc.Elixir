# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.Rehearsals.Context do
  @moduledoc """
  What a request, or work outside a request, runs in: the rehearsal (`nil` for production), the availability
  overrides it carries and how far it may apply them, and why Arc trusts it.

    * `:rehearsal` - the `Cratis.Arc.Rehearsals.Rehearsal`, or `nil` for production
    * `:overrides` - the `x-cratis-availability-overrides` text the request carries, or `nil`
    * `:permission` - how far the overrides may change availability: `:none`, `:narrow` or `:widen`
    * `:availability` - the overrides decoded against the application's manifest and limited by the permission
      (`Cratis.Arc.Availability.Overrides`)
    * `:trust` - why the rehearsal and the overrides are trusted:
      * `:default` - production, nothing asked for
      * `:proof` - covered by a verified v3 forwarded identity proof
      * `:development` - sent to a development host
      * `:policy` - allowed by the switching settings and the switching policy
      * `:scope` - entered in code, outside a request
  """

  alias Cratis.Arc.Availability.Overrides
  alias Cratis.Arc.Rehearsals.Rehearsal

  defstruct rehearsal: nil,
            overrides: nil,
            permission: :none,
            availability: %Overrides{},
            trust: :default

  @type trust :: :default | :proof | :development | :policy | :scope

  @type t :: %__MODULE__{
          rehearsal: Rehearsal.t() | nil,
          overrides: String.t() | nil,
          permission: Overrides.permission(),
          availability: Overrides.t(),
          trust: trust()
        }

  @doc "Production: no rehearsal and no overrides."
  @spec production() :: t()
  def production, do: %__MODULE__{}

  @doc "The name of the rehearsal, or `nil` for production."
  @spec name(t()) :: String.t() | nil
  def name(%__MODULE__{rehearsal: %Rehearsal{name: name}}), do: name
  def name(%__MODULE__{}), do: nil

  @doc "Whether this is production."
  @spec production?(t()) :: boolean()
  def production?(%__MODULE__{rehearsal: rehearsal}), do: rehearsal == nil

  @doc "Whether this is anything else than production as is: a rehearsal, or overrides the caller may apply."
  @spec non_default?(t()) :: boolean()
  def non_default?(%__MODULE__{} = context),
    do: context.rehearsal != nil or (context.overrides != nil and context.permission != :none)
end
