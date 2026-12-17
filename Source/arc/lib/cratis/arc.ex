# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc do
  @moduledoc """
  Arc for Elixir: an opinionated CQRS application framework for Phoenix and Plug, on Cratis
  Chronicle.

  You declare *what* your application does as plain modules, and Arc serves it:

    * `Cratis.Arc.Command` - a request struct with a `handle/2` that decides and returns events
    * `Cratis.Arc.ReadModel` - queries over a Chronicle read model, snapshot or observable
    * `Cratis.Arc.Application` - the supervised runtime that discovers them
    * `Cratis.Arc.Plug` - the Arc HTTP contract, so `@cratis/arc`, `@cratis/arc.react` and Cratis
      Components work against it unchanged
    * `Cratis.Arc.LiveView` - the same commands and queries, called in-process from LiveView
    * `Cratis.Arc.ProxyGenerator` - opt-in TypeScript proxies for React
    * `Cratis.Arc.Test` - ExUnit scenarios that run the real pipelines

  Use `execute/3` and `query/5` to call the pipelines from code.
  """

  alias Cratis.Arc.{Context, CommandResult, Pipeline, QueryResult}

  @doc """
  Executes a command through the full pipeline.

  `command` is a command struct, or a `{module, wire_map}` pair to bind a wire map first.

  ## Options

    * `:principal`, `:tenant`, `:correlation_id`, `:causation_id`, `:metadata` - context values
    * `:rehearsal` - the name of a declared rehearsal to run in, see `Cratis.Arc.Rehearsals`
    * `:branch` - a `Cratis.Chronicle.Branches.Branch` to run in, see `Cratis.Arc.Branches`
    * `:validate_only` - authorize and validate without handling
  """
  @spec execute(module(), struct() | {module(), map()}, keyword()) :: CommandResult.t()
  def execute(application, command, opts \\ [])

  def execute(application, %{__struct__: module} = command, opts),
    do: execute(application, module, command, opts)

  def execute(application, {module, wire}, opts) when is_atom(module) and is_map(wire),
    do: execute(application, module, wire, opts)

  defp execute(application, module, input, opts) do
    {pipeline_opts, context_opts} = Keyword.split(opts, [:validate_only])
    Pipeline.execute_command(module, input, context(application, context_opts), pipeline_opts)
  end

  @doc """
  Executes a query of a read model by function name.

  `args` are the declared parameters, as a map keyed by name (atoms or strings).

  ## Options

    * context options as for `execute/3`
    * `:page`, `:page_size`, `:sort_by`, `:sort_direction` - see `Cratis.Arc.Pipeline.execute_query/5`
  """
  @spec query(module(), module(), atom(), map(), keyword()) :: QueryResult.t()
  def query(application, read_model, name, args \\ %{}, opts \\ []) do
    descriptor = read_model.__arc__()

    query =
      Enum.find(descriptor.queries, &(&1.name == name)) ||
        raise ArgumentError, "#{inspect(read_model)} has no query #{inspect(name)}"

    {query_opts, context_opts} =
      Keyword.split(opts, [:page, :page_size, :sort_by, :sort_direction])

    raw = Map.new(args, fn {k, v} -> {Cratis.Arc.Naming.camel(k), v} end)
    Pipeline.execute_query(descriptor, query, raw, context(application, context_opts), query_opts)
  end

  @doc """
  A new UUID string, for a command key such as a new author's id.

      %RegisterAuthor{id: Cratis.Arc.new_id(), name: "Ada"}

  `:v4` (default) is random, as `Guid.NewGuid()` is on .NET. `:v7` is time-ordered, as
  `Guid.CreateVersion7()` is: ids made later sort after those made earlier, which keeps the index of a
  collection keyed by it compact and lets a list be ordered by id. Either is stored the same way, as the
  standard UUID representation (BSON binary subtype 4, see `Cratis.Arc.MongoDB.Document`).
  """
  @spec new_id(:v4 | :v7) :: String.t()
  def new_id(version \\ :v4)
  def new_id(:v4), do: Context.new_correlation_id()

  def new_id(:v7) do
    <<rand_a::12, rand_b::62, _::6>> = :crypto.strong_rand_bytes(10)
    uuid(<<System.os_time(:millisecond)::48, 7::4, rand_a::12, 2::2, rand_b::62>>)
  end

  defp uuid(
         <<a::binary-size(4), b::binary-size(2), c::binary-size(2), d::binary-size(2),
           e::binary-size(6)>>
       ),
       do: Enum.map_join([a, b, c, d, e], "-", &Base.encode16(&1, case: :lower))

  @doc """
  Builds a context for `application` from the given options. `:rehearsal` enters a declared rehearsal by name
  (or takes a `Cratis.Arc.Rehearsals.Context`); without it the context is production.

  `:event_context` builds the context of a reactor handling an event: a
  `Cratis.Chronicle.Events.EventContext` gives the tenant (the namespace the event was appended in), the
  rehearsal (`Cratis.Arc.Rehearsals.of_event/2`) and the correlation id, unless the options give them. Commands
  run with it append in the event's tenant and rehearsal.

  `:branch` enters a `Cratis.Chronicle.Branches.Branch` with `Cratis.Arc.Branches.enter/2`: the context runs in the
  branch and its origin. An event appended in a branch enters that branch.

  In a rehearsal, `ctx.chronicle` addresses the rehearsal's namespace, see `Cratis.Arc.Chronicle.Rehearsals`, and
  in a branch the branch's namespace.
  """
  @spec context(module(), keyword()) :: Context.t()
  def context(application, opts \\ []) do
    chronicle = Cratis.Arc.Application.state(application).config[:chronicle]
    opts = from_event(application, chronicle, opts)
    {branch, opts} = Keyword.pop(opts, :branch)

    opts =
      case Keyword.get(opts, :rehearsal) do
        %Cratis.Arc.Rehearsals.Context{} -> opts
        nil -> Keyword.delete(opts, :rehearsal)
        name -> Keyword.put(opts, :rehearsal, Cratis.Arc.Rehearsals.enter(application, name))
      end

    base = Context.new(Keyword.merge([application: application, chronicle: chronicle], opts))

    chronicle =
      base.chronicle
      |> Cratis.Arc.Tenancy.chronicle_options(base.tenant)
      |> Cratis.Arc.Chronicle.Rehearsals.scope(base.rehearsal)

    case branch do
      nil -> %{base | chronicle: chronicle}
      branch -> Cratis.Arc.Branches.enter(%{base | chronicle: chronicle}, branch)
    end
  end

  defp from_event(application, chronicle, opts) do
    case Keyword.pop(opts, :event_context) do
      {nil, opts} ->
        opts

      {%{namespace: namespace} = event, opts} ->
        opts
        |> Keyword.put_new_lazy(:rehearsal, fn ->
          Cratis.Arc.Rehearsals.of_event(application, event)
        end)
        |> Keyword.put_new_lazy(:tenant, fn -> tenant_of(namespace, chronicle || []) end)
        |> put_branch(chronicle, event)
        |> then(fn opts ->
          case Map.get(event, :correlation_id) do
            id when is_binary(id) and id != "" -> Keyword.put_new(opts, :correlation_id, id)
            _none -> opts
          end
        end)
    end
  end

  defp put_branch(opts, chronicle, event) do
    if Keyword.has_key?(opts, :branch) do
      opts
    else
      case Cratis.Arc.Branches.of_event(chronicle, event) do
        nil -> opts
        branch -> Keyword.put(opts, :branch, branch)
      end
    end
  end

  # The tenant whose namespace an event was appended in: none for the namespace the application works in by
  # default.
  defp tenant_of(namespace, chronicle) when is_binary(namespace) and namespace != "" do
    production = Cratis.Arc.Chronicle.Rehearsals.production_of(namespace)

    if Cratis.Arc.Tenancy.default?(production) or
         production == Cratis.Arc.Chronicle.Rehearsals.production_namespace(chronicle),
       do: nil,
       else: production
  end

  defp tenant_of(_namespace, _chronicle), do: nil
end
