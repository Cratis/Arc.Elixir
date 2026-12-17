# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.SystemOwnerRole do
  @moduledoc """
  A role for the organization that owns the solution, such as the staff of the company that runs a service for its
  customers, declared as a module.

      defmodule MyApp.Roles.Support do
        @moduledoc "Helps customers on behalf of the system owner."
        use Cratis.Arc.SystemOwnerRole
      end

  It is `Cratis.Arc.Role` with the role marked for the system owner, and takes the same options. Whatever manages role
  assignments for the application, such as Cratis Identity, surfaces the role and lets it be assigned only in the system owner
  tenant, and a person who holds it there holds it in every tenant they enter. The marker grants the role to nobody. It is not
  `:operator_only`, which says who may assign a role rather than where.
  """

  @doc false
  defmacro __using__(opts) do
    quote do
      use Cratis.Arc.Role, Keyword.put(unquote(opts), :system_owner, true)
    end
  end
end
