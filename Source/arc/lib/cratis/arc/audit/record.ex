# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.Audit.Record do
  @moduledoc """
  An audited action: who (`subject`, the caller's id), in which tenant and rehearsal, a `detail`, such as
  the override permission or why a rehearsal was trusted, and for a refused selection the `refusal`
  (`not-available`, `forbidden`, `not-permitted`, `switching-not-allowed`, `undeclared` or `not-proven`). `application` is the
  Arc application that recorded it, set by `Cratis.Arc.Audit.record/2`.
  """

  defstruct [:action, :subject, :tenant, :rehearsal, :detail, :refusal, :application]

  @type t :: %__MODULE__{
          action: Cratis.Arc.Audit.action(),
          subject: String.t() | nil,
          tenant: String.t() | nil,
          rehearsal: String.t() | nil,
          detail: String.t() | nil,
          refusal: String.t() | nil,
          application: module() | nil
        }
end
