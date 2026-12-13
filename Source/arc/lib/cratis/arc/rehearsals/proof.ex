# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.Rehearsals.Proof do
  @moduledoc false

  # What a verified v3 forwarded identity proof covers for the request being authenticated: the rehearsal, the
  # availability overrides and the override permission AuthProxy wrote. The signed forwarding verifier records
  # it in the process that authenticates the request and the request builder takes it right after, so it never
  # outlives the request (a connection process may serve several).

  defstruct [:rehearsal, :overrides, :permission]

  @type t :: %__MODULE__{
          rehearsal: String.t() | nil,
          overrides: String.t() | nil,
          permission: String.t() | nil
        }

  @key {__MODULE__, :verified}

  @doc false
  @spec record(t()) :: :ok
  def record(%__MODULE__{} = proof) do
    Process.put(@key, proof)
    :ok
  end

  @doc false
  @spec clear() :: :ok
  def clear do
    Process.delete(@key)
    :ok
  end

  @doc false
  @spec take() :: t() | nil
  def take, do: Process.delete(@key)
end
