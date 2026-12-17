# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.Role do
  @moduledoc """
  A role the application uses, declared as a module.

      defmodule MyApp.Roles.Reader do
        @moduledoc "Reads the workspace."
        use Cratis.Arc.Role
      end

      defmodule MyApp.Roles.Maintainer do
        @moduledoc "Runs the workspace."
        use Cratis.Arc.Role,
          name: "workspace-maintainer",
          carries: [MyApp.Roles.Reader, "cratis-identity:access-administrator"],
          operator_only: true
      end

      defmodule MyApp.Workspace.Rename do
        use Cratis.Arc.Command
        authorize roles: [MyApp.Roles.Maintainer, MyApp.Roles.Reader]
        ...
      end

  The last segment of the module name is the name of the role, unless `:name` gives another, which is what to do when the
  role already exists as a claim. The summary of the module documentation is its description, unless `:description` gives
  another. `:carries` lists the roles a holder also holds, role modules or names (for a role that is not a module of this
  application, such as a role of Cratis Identity), and `:operator_only` says that only the operator may assign the role.

  A role for the organization that owns the solution, such as its support staff, is a system owner role: `use
  Cratis.Arc.SystemOwnerRole` instead of `use Cratis.Arc.Role`, or `system_owner: true`. It is surfaced and assignable only
  in the system owner tenant, and a holder there holds it in every tenant they enter. It is not `:operator_only`, which says
  who may assign a role rather than where.

  Arc finds role modules where it finds commands and read models (the `:otp_app` it scans, or the `:artifacts` it is given) and
  lists them in the authorization manifest, `GET /.cratis/authorization`, whether or not an operation requires them.
  `authorize roles: [...]` takes role modules and names alike, so existing declarations keep working. A role without a
  module is declared with the `:roles` option of the application: `roles: [[name: "Support", description: "..."]]`.
  Declaring a role grants it to nobody and changes no check.
  """

  @type declaration :: %{
          name: String.t(),
          description: String.t(),
          carries: [String.t()],
          operator_only: boolean(),
          system_owner: boolean()
        }

  @doc false
  defmacro __using__(opts) do
    quote do
      @arc_role_opts unquote(opts)
      @before_compile Cratis.Arc.Role
    end
  end

  @doc false
  defmacro __before_compile__(env) do
    opts = Module.get_attribute(env.module, :arc_role_opts) || []
    doc = Cratis.Arc.Docs.summary(Module.get_attribute(env.module, :moduledoc))
    declared = Macro.escape(Keyword.put_new(opts, :description, doc || ""))

    quote do
      @doc false
      def __arc_role__,
        do: Keyword.put_new(unquote(declared), :name, Cratis.Arc.Role.default_name(__MODULE__))
    end
  end

  @doc false
  @spec default_name(module()) :: String.t()
  def default_name(module), do: module |> Module.split() |> List.last()

  @doc """
  The name of a role given as a role module or a name.

      iex> Cratis.Arc.Role.name("Admin")
      "Admin"
  """
  @spec name(module() | String.t()) :: String.t()
  def name(role) when is_binary(role), do: role

  def name(role) when is_atom(role) do
    # ensure_compiled waits for a role that is still being compiled, as a command naming one is.
    if match?({:module, _}, Code.ensure_compiled(role)) and
         function_exported?(role, :__arc_role__, 0) do
      Keyword.fetch!(role.__arc_role__(), :name)
    else
      raise ArgumentError,
            "#{inspect(role)} is not a role: use Cratis.Arc.Role in it, or give the name of the role"
    end
  end

  @doc """
  What a role module, or a keyword list of `:name`, `:description`, `:carries`, `:operator_only` and `:system_owner`, declares.
  """
  @spec declaration(module() | keyword()) :: declaration()
  def declaration(role) when is_atom(role) do
    name(role)
    declaration(role.__arc_role__())
  end

  def declaration(opts) when is_list(opts) do
    %{
      name: Keyword.fetch!(opts, :name),
      description: Keyword.get(opts, :description) || "",
      carries: opts |> Keyword.get(:carries, []) |> List.wrap() |> Enum.map(&name/1),
      operator_only: Keyword.get(opts, :operator_only, false),
      system_owner: Keyword.get(opts, :system_owner, false)
    }
  end

  @doc false
  @spec modules([module()]) :: [module()]
  def modules(candidates) do
    candidates
    |> Enum.filter(&(Code.ensure_loaded?(&1) and function_exported?(&1, :__arc_role__, 0)))
    |> Enum.sort_by(&inspect/1)
  end
end
