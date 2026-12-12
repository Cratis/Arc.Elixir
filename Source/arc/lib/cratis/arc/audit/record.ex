# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.Audit.Record do
  @moduledoc """
  An audited action: who (`subject`, the caller's id), in which tenant and rehearsal, and a `detail`, such as
  the override permission or why a rehearsal was trusted.
  """

  defstruct [:action, :subject, :tenant, :rehearsal, :detail]

  @type t :: %__MODULE__{
          action: Cratis.Arc.Audit.action(),
          subject: String.t() | nil,
          tenant: String.t() | nil,
          rehearsal: String.t() | nil,
          detail: String.t() | nil
        }
end
