# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.Branches.BranchCannotStartInABranch do
  @moduledoc """
  Work that runs in a branch tried to start another branch. Chronicle has no branch on a branch. This is
  `BranchCannotStartInABranch` of Arc for .NET.
  """
  defexception [:name, :namespace]

  @type t :: %__MODULE__{name: String.t(), namespace: String.t() | nil}

  @impl true
  def message(%{name: name, namespace: namespace}),
    do:
      "The branch '#{name}' cannot be started from '#{namespace}': work running in a branch cannot start another branch."
end
