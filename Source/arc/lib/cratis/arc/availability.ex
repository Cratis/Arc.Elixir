# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.Availability do
  @moduledoc """
  Availability: which parts of an application (commands and queries, grouped in modules, features and
  slices) exist for the caller in front of you. It is the same model as Arc for .NET and Screenplay:
  audiences, blocks (`for`, `when`, `with`, `not`), gates on module, feature, slice, command and query,
  and suspension.

  It is one gate, and it runs first: before `Cratis.Arc.Filter`, authorization, binding and validation. A
  part that is not available answers `403` with the reason `NotAvailable`, a suspended part `403` with
  `Suspended`; a decision that cannot be made (a store that is down) is a retryable error, `503`,
  never a denial.

  ## Declaring

  A command, a read model or a single query declares its gate with `available`:

      defmodule MyApp.Fleet.Vessels.DockVessel do
        use Cratis.Arc.Command
        available for: ["Plus", "Admin"], with: "Reported", when: MyApp.HasPaidInvoice
      end

  The vocabulary (audiences, blocks, scopes, provided values) lives in a
  `Cratis.Arc.Availability.Definition`. Configure it, and where audiences and suspensions come from:

      config :my_app, MyApp.Arc,
        availability: [
          definition: MyApp.Availability,
          audience_source: Cratis.Arc.Availability.Memory,
          suspension_source: Cratis.Arc.Availability.Memory,
          pubsub: MyApp.PubSub
        ]

  Words: audiences are *granted* and *withdrawn*; parts are *suspended* and *resumed*.

  ## Rehearsals and overrides

  What a request sees is layered: the gates and the grants the caller really holds, then the preset of the
  [rehearsal](`Cratis.Arc.Rehearsals`) it runs in (the audiences it grants, the parts it suspends), then the
  availability overrides the caller sends with the request (`Cratis.Arc.Availability.Overrides`). A suspension
  is never overridable, whether real or in the preset. Sources can grant and suspend for one rehearsal: the
  audience source gets the `:rehearsal` of the subject, and a suspension source may implement `suspended_in/1`.

  ## Sources

    * `Cratis.Arc.Availability.AudienceSource` - who holds which audience (tenant and user are given)
    * `Cratis.Arc.Availability.SuspensionSource` - the paths an operator suspended
    * `Cratis.Arc.Availability.Memory` - both, in memory, for specifications and samples

  A source tells the application when it changes with `changed/1`: open sessions of
  `/.cratis/availability` decide again, on every node when `:pubsub` is configured.
  """

  alias Cratis.Arc.Availability.{Engine, Overrides, Paths}
  alias Cratis.Arc.Context

  @topic :arc_availability

  @doc "The Arc notifier topic that open availability observers listen to."
  @spec topic() :: atom()
  def topic, do: @topic

  @doc "The availability configuration of an application, or `nil`."
  @spec config(module()) :: keyword() | nil
  def config(app), do: Keyword.get(app.config(), :availability)

  @doc "Whether the application configured availability."
  @spec enabled?(module()) :: boolean()
  def enabled?(app), do: config(app) != nil

  @doc """
  Tells the application that audiences or suspensions changed. Observers decide again on this node
  and, when a `:pubsub` is configured, on every node.
  """
  @spec changed(module()) :: :ok
  def changed(app) do
    Cratis.Arc.Notifier.notify(app, @topic)

    with config when is_list(config) <- config(app),
         pubsub when not is_nil(pubsub) <- config[:pubsub],
         true <- Code.ensure_loaded?(Phoenix.PubSub) do
      Phoenix.PubSub.broadcast_from(
        pubsub,
        self(),
        pubsub_topic(app),
        {:arc_availability_changed, app}
      )
    end

    :ok
  end

  @doc false
  def pubsub_topic(app), do: "arc:availability:" <> inspect(app)

  # --- Building the parts -------------------------------------------------------------------

  @doc false
  def build(config, commands, read_models) do
    availability = config[:availability]
    definition = definition(availability)
    segments = config[:segments_to_skip]

    commands =
      for d <- commands do
        part(d, "command", inspect(d.module), segments, definition, [d.availability])
      end

    queries =
      for d <- read_models, q <- d.queries do
        part(d, "readModel", Cratis.Arc.Descriptor.query_name(d, q), segments, definition, [
          d.availability,
          q.availability
        ])
      end

    parts = commands ++ queries

    %{
      definition: definition,
      parts: Map.new(parts, &{&1.key, &1}),
      list: Enum.sort_by(parts, & &1.name),
      conditions: conditions(definition, parts),
      overrides_manifest:
        Overrides.manifest_of(Enum.map(definition.audiences, & &1["name"]), parts)
    }
  end

  defp definition(nil), do: Cratis.Arc.Availability.Definition.empty()

  defp definition(config) do
    case config[:definition] do
      nil -> Cratis.Arc.Availability.Definition.empty()
      module -> module.__availability__()
    end
  end

  defp part(descriptor, kind, name, segments, definition, own) do
    {module, feature, slice} = Cratis.Arc.Descriptor.slice_location(descriptor, segments)
    namespace = Enum.join(descriptor.namespace, ".")

    scopes =
      definition.scopes
      |> Enum.filter(
        &(namespace == &1["namespace"] or String.starts_with?(namespace, &1["namespace"] <> "."))
      )
      |> Enum.sort_by(&{String.length(&1["namespace"]), &1["namespace"]})
      |> Enum.map(& &1["gate"])

    key =
      case kind do
        "command" -> {:command, descriptor.module}
        _ -> {:query, descriptor.module, name}
      end

    %{
      key: key,
      name: name,
      kind: kind,
      module: module,
      feature: feature,
      slice: slice,
      path: Paths.for_part(module, feature, slice, name),
      owner: inspect(descriptor.module),
      owner_path: Paths.for_part(module, feature, slice, inspect(descriptor.module)),
      gates: scopes ++ Enum.reject(own, &is_nil/1)
    }
  end

  # Named conditions by name, from every gate of every part, scope and block.
  defp conditions(definition, parts) do
    gates =
      Enum.flat_map(parts, & &1.gates) ++
        Enum.map(definition.blocks, & &1["gate"]) ++ Enum.map(definition.scopes, & &1["gate"])

    gates |> Enum.flat_map(&named/1) |> Map.new(fn name -> {name, Module.concat([name])} end)
  end

  defp named(%{"kind" => "named", "name" => name}), do: [name]
  defp named(%{"items" => items}), do: Enum.flat_map(items, &named/1)
  defp named(%{"condition" => condition}), do: named(condition)
  defp named(_), do: []

  # --- Deciding ------------------------------------------------------------------------------

  @typedoc "What the hook decided."
  @type verdict :: :ok | {:denied, String.t()} | {:error, term()}

  @doc "Decides a command for a context, over the arguments it was sent with."
  @spec check_command(Context.t(), module(), map() | struct()) :: verdict()
  def check_command(%Context{application: nil}, _module, _input), do: :ok
  def check_command(ctx, module, input), do: check(ctx, {:command, module}, input)

  @doc "Decides a query for a context, over the arguments it was asked with."
  @spec check_query(
          Context.t(),
          Cratis.Arc.Descriptor.t(),
          Cratis.Arc.Descriptor.Query.t(),
          map()
        ) :: verdict()
  def check_query(%Context{application: nil}, _descriptor, _query, _args), do: :ok

  def check_query(ctx, descriptor, query, args),
    do:
      check(
        ctx,
        {:query, descriptor.module, Cratis.Arc.Descriptor.query_name(descriptor, query)},
        args
      )

  @doc """
  Decides a part by its key (`{:command, module}` or `{:query, module, name}`, as listed in the parts of the
  application) for a context. A part the application does not know is available.
  """
  @spec check_part(Context.t(), tuple(), map()) :: verdict()
  def check_part(%Context{application: nil}, _key, _args), do: :ok
  def check_part(ctx, key, args), do: check(ctx, key, args)

  @doc """
  The parts of an application that sit at or below a module, feature, sub-feature or slice, given as the
  segments of its path, for example `["Fleet", "Commercial", "Packages"]`.
  """
  @spec parts_under(module(), [String.t()]) :: [map()]
  def parts_under(app, segments) do
    case Cratis.Arc.Application.state(app)[:availability] do
      %{list: list} -> Enum.filter(list, &(Enum.take(location(&1), length(segments)) == segments))
      _ -> []
    end
  end

  @doc "Whether the application has any part at all, that is, whether availability decides anything."
  @spec any_parts?(module()) :: boolean()
  def any_parts?(app) do
    match?(%{list: [_ | _]}, Cratis.Arc.Application.state(app)[:availability])
  end

  defp location(%{module: module, feature: feature, slice: slice}),
    do: Enum.reject([module | String.split(feature, ".")] ++ [slice], &(&1 in [nil, ""]))

  defp check(ctx, key, arguments) do
    app = ctx.application
    state = Cratis.Arc.Application.state(app)

    with %{parts: parts} <- state[:availability],
         %{} = part <- parts[key] do
      layers = layers(ctx)
      if decidable?(state, part, layers), do: decide(app, ctx, state, part, arguments), else: :ok
    else
      _ -> :ok
    end
  end

  # A part nothing gates, with nothing suspendable and nothing layered on it, never reaches a source.
  defp decidable?(state, part, layers) do
    part.gates != [] or state.config[:availability][:suspension_source] != nil or
      layers.rehearsal != nil or not Overrides.empty?(layers.overrides)
  end

  # What is layered on the gates and the real grants for the context: the preset of its rehearsal, then the
  # overrides the caller may apply.
  defp layers(ctx) do
    current = Cratis.Arc.Rehearsals.current(ctx)
    %{rehearsal: current.rehearsal, overrides: current.availability}
  end

  # A suspension is decided first, before any override and any gate: neither a real suspension nor one in the
  # rehearsal preset can be overridden. What the caller switched for its own request comes next, whatever the
  # gates say, and the gates last.
  defp decide(app, ctx, state, part, arguments) do
    env = environment(app, ctx, state, arguments)

    if Engine.suspended?(part, env.suspended),
      do: {:denied, "Suspended"},
      else: switched(part, env, Overrides.switch(env.layers.overrides, part))
  rescue
    exception -> {:error, exception}
  catch
    {:availability_failure, reason} -> {:error, reason}
  end

  defp switched(_part, _env, :off), do: {:denied, "NotAvailable"}
  defp switched(_part, _env, :on), do: :ok

  defp switched(part, env, :none) do
    case Engine.decide(part, env) do
      {:ok, decision} -> verdict(part, decision)
      {:error, reason} -> {:error, reason}
    end
  end

  defp verdict(_part, :available), do: :ok
  defp verdict(_part, :suspended), do: {:denied, "Suspended"}

  defp verdict(part, {_unavailable, causes}) do
    require Logger
    Logger.debug("Arc availability: #{part.name} is not available (#{Enum.join(causes, "; ")})")
    {:denied, "NotAvailable"}
  end

  @doc false
  def environment(app, ctx, state, arguments) do
    layers = layers(ctx)
    config = state.config[:availability]

    app
    |> gates_environment(ctx, state, arguments, layers)
    |> Map.put(:suspended, suspended(config[:suspension_source], layers.rehearsal))
  end

  defp gates_environment(app, ctx, state, arguments, layers) do
    config = state.config[:availability]
    availability = state.availability

    values =
      Map.new(availability.definition.values, fn %{name: name, provider: provider} ->
        {name, provider_fun(provider)}
      end)

    %{
      ambient: ambient(ctx, arguments),
      audiences: fn -> audiences(app, config, availability, ctx, layers) end,
      values: values,
      blocks: Map.new(availability.definition.blocks, &{&1["name"], &1["gate"]}),
      conditions: availability.conditions,
      suspended: [],
      layers: layers
    }
  end

  @doc """
  Whether a gate expression (as `Cratis.Arc.Availability.Declaration.gate/1` builds it) holds for the caller of
  `ctx` as in production: over its tenant, user and system grants only, without any rehearsal preset,
  rehearsal-level grant or availability override. This is how the availability of a rehearsal is decided, so a
  rehearsal never grants access to itself.

  A gate that cannot be decided, or an application without availability, does not hold.
  """
  @spec available_to?(Context.t(), map()) :: boolean()
  def available_to?(%Context{application: app} = ctx, gate) when is_map(gate) do
    state = Cratis.Arc.Application.state(app)

    case {state[:availability], state.config[:availability]} do
      {%{definition: _}, config} when is_list(config) ->
        production = %{rehearsal: nil, overrides: Overrides.none()}
        conditions = gate |> named() |> Map.new(&{&1, Module.concat([&1])})

        env =
          app
          |> gates_environment(ctx, state, %{}, production)
          |> Map.update!(:conditions, &Map.merge(conditions, &1))

        case Engine.decide(%{name: "rehearsal", path: "", gates: [gate]}, env) do
          {:ok, decision} ->
            Engine.available?(decision)

          {:error, reason} ->
            undecided(reason)
        end

      _no_availability ->
        false
    end
  rescue
    exception -> undecided(Exception.message(exception))
  end

  defp undecided(reason) do
    require Logger
    Logger.warning("The availability of a rehearsal could not be decided: #{inspect(reason)}")
    false
  end

  defp suspended(source, rehearsal) do
    preset = if rehearsal, do: rehearsal.suspends, else: []

    from_source =
      case source do
        nil -> []
        source -> paths(source.suspended()) ++ suspended_in(source, rehearsal)
      end

    from_source ++ preset
  end

  defp suspended_in(_source, nil), do: []

  defp suspended_in(source, rehearsal) do
    if Code.ensure_loaded?(source) and function_exported?(source, :suspended_in, 1),
      do: paths(source.suspended_in(rehearsal.name)),
      else: []
  end

  defp paths({:ok, paths}), do: paths
  defp paths({:error, reason}), do: throw({:availability_failure, reason})

  defp provider_fun(fun) when is_function(fun, 1), do: fun
  defp provider_fun(module) when is_atom(module), do: &module.value/1

  defp ambient(ctx, arguments) do
    # The tenant and the identity come from the server and nothing in the arguments replaces them.
    %{
      "tenant" => ctx.tenant,
      "identity" => %{"user" => ctx.principal.id, "isSystem" => false},
      "arguments" => wire_arguments(arguments)
    }
  end

  defp wire_arguments(%{__struct__: _} = struct),
    do: struct |> Map.from_struct() |> wire_arguments()

  defp wire_arguments(map) when is_map(map),
    do:
      Map.new(map, fn {key, value} -> {key |> to_string() |> Cratis.Arc.Naming.camel(), value} end)

  defp wire_arguments(_other), do: %{}

  # What the caller really holds, plus the audiences the rehearsal preset grants, plus the audiences the
  # overrides switch on, minus the ones they switch off. Only declared audiences are ever matched.
  defp audiences(app, config, availability, ctx, layers) do
    declared = MapSet.new(availability.definition.audiences, & &1["name"])
    preset = if layers.rehearsal, do: layers.rehearsal.grants, else: []

    case held(app, config, ctx, layers.rehearsal) do
      {:ok, names} ->
        {:ok,
         layers.overrides
         |> Overrides.audiences(names ++ preset)
         |> Enum.filter(&MapSet.member?(declared, &1))}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp held(app, config, ctx, rehearsal) do
    case config[:audience_source] do
      nil ->
        {:ok, []}

      source ->
        source.grants(%{
          tenant: ctx.tenant,
          user: ctx.principal.id,
          rehearsal: rehearsal && rehearsal.name,
          application: app
        })
    end
  end

  @doc """
  The parts that are not available to the caller of `ctx`, as the `/.cratis/availability` answer
  lists them. `opts` may carry `:part` (a part name) and `:arguments` (a map) to ask about one part.

  Returns `{:ok, [%{name:, module:, feature:, slice:, reason:}]}`, or `{:error, reason}` when a
  decision cannot be made.
  """
  @spec unavailable(Context.t(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def unavailable(%Context{application: app} = ctx, opts \\ []) do
    state = Cratis.Arc.Application.state(app)

    case state[:availability] do
      nil ->
        {:ok, []}

      availability ->
        parts =
          case opts[:part] do
            nil -> availability.list
            name -> Enum.filter(availability.list, &(&1.name == name))
          end

        arguments = opts[:arguments] || %{}

        Enum.reduce_while(parts, {:ok, []}, fn part, {:ok, acc} ->
          case decide(app, ctx, state, part, arguments) do
            :ok ->
              {:cont, {:ok, acc}}

            {:denied, reason} ->
              {:cont, {:ok, [refusal(part, reason) | acc]}}

            {:error, reason} ->
              {:halt, {:error, reason}}
          end
        end)
        |> case do
          {:ok, list} -> {:ok, Enum.reverse(list)}
          error -> error
        end
    end
  end

  defp refusal(part, reason),
    do: %{
      "name" => part.name,
      "module" => part.module,
      "feature" => part.feature,
      "slice" => part.slice,
      "reason" => reason
    }
end
