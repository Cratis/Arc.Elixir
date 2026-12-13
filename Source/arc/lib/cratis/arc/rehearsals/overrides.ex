# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.Rehearsals.Overrides do
  @moduledoc """
  Who may override availability inside a rehearsal, from its `overrides:` declaration:

    * `:permission` - how far: `:none` (the default, nobody), `:narrow` (switch off only) or `:widen`
    * `:availability` - the gate expression of its `available:` declaration, or `nil`
    * `:authorization` - the authorization requirement of its `authorize:` declaration, or `nil`

  A caller gets the permission when it passes both gates, evaluated like the gates of the rehearsal itself.
  Declaring neither gate gives the permission to nobody outside a development host.
  """

  defstruct permission: :none, availability: nil, authorization: nil

  @type t :: %__MODULE__{
          permission: Cratis.Arc.Availability.Overrides.permission(),
          availability: map() | nil,
          authorization: Cratis.Arc.Authorization.requirement() | nil
        }
end
