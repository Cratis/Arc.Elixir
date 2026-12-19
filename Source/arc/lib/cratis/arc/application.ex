# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.Application do
  @moduledoc """
  The runtime of one Arc application: discovery, configuration and the processes that serve
  observable queries.

      defmodule MyApp.Arc do
        use Cratis.Arc.Application, otp_app: :my_app
      end

  Start it in your supervision tree, after the Chronicle client:

      children = [
        {Cratis.Chronicle.Client, ...},
        MyApp.Arc
      ]

  There is no global configuration. Everything is scoped to the application module, so tests
  and several Arc applications in one VM stay isolated.

  ## Options

  Options are given to `use` and merged over `config :my_app, MyApp.Arc, [...]`.

    * `:otp_app` - (required) the OTP application whose modules are scanned for commands and
      read models (anything defining `__arc__/0`)
    * `:artifacts` - an explicit list of modules instead of scanning `:otp_app`
    * `:route_prefix` - default `"api"`
    * `:segments_to_skip` - leading module-name segments dropped from routes, slice locations
      and proxy folders; default `1` (the application name)
    * `:display_names` - how the declared `id:` of a command, read model, event type or reactor is
      shown by `/.cratis/structure` and the event model: `:pascal_case` (default,
      `"register-author"` is `"RegisterAuthor"`), `:kebab_case`, `:as_declared` or a function of the id
    * `:chronicle` - options given to every Chronicle call, for example `[client: MyApp.Chronicle]`
    * `:authentication` - a list of `Cratis.Arc.Authentication` handler modules, run in order
    * `:policies` - `[name: PolicyModule]` for `Cratis.Arc.Policy`
    * `:roles` - roles declared without a `Cratis.Arc.Role` module, each `[name:, description:, carries:, operator_only:]`;
      role modules are found like commands. Both are in `GET /.cratis/authorization`
    * `:filters` - `Cratis.Arc.Filter` modules: cross-cutting rules that run for every command and query
    * `:tenant_header` - default `"x-cratis-tenant-id"`; the header the `:header` tenancy resolver
      reads, and the fallback of the `:subdomain` one
    * `:tenancy` - how the tenant is resolved, see `Cratis.Arc.Tenancy`: `resolver` (`:header`, `:query`,
      `:claim`, `:subdomain`, `:fixed`, `:development` or a module), `header`, `query_parameter`,
      `claim_type`, `base_domain` and `tenant_id`. A named tenant also selects the Chronicle
      namespace of every call made through the context
    * `:development_context` - what a development tool such as Lens is told at `GET /.cratis/context`, besides the
      tenant header (derived from `:tenancy`): `headers` (a list of `%{name:, value:, description:}`, headers to send
      with the selected user and tenant, `value` may use variables such as `"{user.id}"`) and
      `replace_identity_headers` (`true` when `headers` carry the identity, so the tool leaves out the Microsoft
      ones). Default: no headers. See [Tenancy](Documentation/tenancy.md#development-context)
    * `:correlation_header` - default `"x-correlation-id"`
    * `:max_body_bytes` - request body limit; default `1_000_000`
    * `:introspection` - who may read the discovery routes (`/.cratis/commands`, `/.cratis/queries`, `/.cratis/authorization`,
      `/.cratis/identity-details/schema`, `/.cratis/users`, `/.cratis/tenants`): `:authenticated`
      (default), `:anonymous` or `false` to remove them. `/.cratis/me` is not affected
    * `:event_model` - serve the event model explorer at `/.cratis/event-model`, see `Cratis.Arc.EventModel`:
      default `false`; opt in with `event_model: true` in `config/dev.exs`. `:event_model_apps` lists further OTP
      applications whose embedded event models it shows
    * `:localization` - opt-in UI language policy; see `Cratis.Arc.Localization`
    * `:message_catalogs` - application message catalogs registered together at initialization
    * `:expose_exceptions` - include exception messages and stack traces in results; default
      `false`, which replaces them with a generic message (the detail is always logged)
    * `:claims_transformations` - `Cratis.Arc.ClaimsTransformation` modules, run in order on the authenticated
      principal; default `[]`
    * `:roles_providers` - `Cratis.Arc.RolesProvider` modules whose roles are added to the principal's after the
      transformations; default `[]`
    * `:identity_details` - the `Cratis.Arc.Identity.Provider` module to use; by default the single
      provider found in `:otp_app`. Without a provider `/.cratis/me` is not served
    * `:trust_forwarded_identity_headers` - let `Cratis.Arc.Authentication.MicrosoftIdentityPlatform` accept the
      `x-ms-client-principal*` headers; default `false`. Enable only behind an ingress that
      authenticates callers and strips client-supplied identity headers
    * `:forwarded_identity` - signed forwarded identity, see `Cratis.Arc.Identity.SignedForwarding`:
      `enabled`, `audience`, `keys: [[key_id:, secret_base64:]]`
    * `:on_behalf_of` - acting on behalf of a user, see `Cratis.Arc.Identity.OnBehalfOf`: `enabled`, `issuer`,
      `audience`, `service`, `clock_skew` (seconds), `signing_keys: [[key_id:, public_key_pem:]]`
    * `:rehearsals` - the declared rehearsals, see `Cratis.Arc.Rehearsals`: a list of
      `[name:, description:, available:, authorize:, overrides:, grants:, suspends:, chronicle:]`
    * `:switching` - what callers may switch, see `Cratis.Arc.Switching`: `allow_tenant_switching`,
      `allow_rehearsal_switching` and `policy`
    * `:development_host` - whether this is a development host, where a rehearsal and availability overrides
      are accepted as sent; default `false`. Opt in with `development_host: true` in `config/dev.exs`
    * `:rehearsal_configuration` - the configuration keys of the OTP application that integrations read per
      rehearsal, reported at startup when a rehearsal has none of its own, see
      `Cratis.Arc.Rehearsals.Configuration`; default `[]`
    * `:audit` - the `Cratis.Arc.Audit` module recording switching; default `Cratis.Arc.Audit.Logging`
  """

  alias Cratis.Arc.Descriptor
  alias Cratis.Arc.Localization.{Catalog, Policy}

  @key __MODULE__

  @doc false
  defmacro __using__(opts) do
    quote do
      @arc_application_opts unquote(opts)

      @doc false
      def child_spec(init_arg) do
        %{
          id: __MODULE__,
          start: {Cratis.Arc.Application.Supervisor, :start_link, [__MODULE__, init_arg]},
          type: :supervisor
        }
      end

      @doc "The merged configuration of this application."
      @spec config() :: keyword()
      def config, do: Cratis.Arc.Application.config(__MODULE__, @arc_application_opts)
    end
  end

  @doc false
  @spec config(module(), keyword()) :: keyword()
  def config(app, compile_opts) do
    otp_app = Keyword.fetch!(compile_opts, :otp_app)
    runtime = Application.get_env(otp_app, app, [])

    [
      route_prefix: "api",
      segments_to_skip: 1,
      display_names: :pascal_case,
      chronicle: [],
      authentication: [Cratis.Arc.Authentication.FromAssigns],
      claims_transformations: [],
      roles_providers: [],
      policies: [],
      roles: [],
      filters: [],
      tenant_header: "x-cratis-tenant-id",
      tenancy: [],
      correlation_header: "x-correlation-id",
      max_body_bytes: 1_000_000,
      single_request_subscribe: false,
      allowed_websocket_origins: nil,
      introspection: :authenticated,
      event_model: false,
      event_model_apps: [],
      trust_forwarded_identity_headers: false,
      forwarded_identity: [enabled: false, audience: "", keys: []],
      on_behalf_of: [
        enabled: false,
        issuer: "",
        audience: "",
        service: "",
        clock_skew: 30,
        signing_keys: []
      ],
      rehearsals: [],
      switching: [],
      development_host: false,
      rehearsal_configuration: [],
      audit: Cratis.Arc.Audit.Logging,
      expose_exceptions: false
    ]
    |> Keyword.merge(compile_opts)
    |> Keyword.merge(runtime)
    |> validate_opt_in!(:development_host)
    |> validate_opt_in!(:event_model)
  end

  defp validate_opt_in!(config, option) do
    if config[option] == :auto do
      raise ArgumentError,
            "#{option}: :auto is no longer supported. Set #{option}: true in config/dev.exs to opt in."
    end

    config
  end

  @doc """
  The artifact descriptors of an application: `%{commands: [...], read_models: [...]}`.
  """
  @spec artifacts(module()) :: %{commands: [Descriptor.t()], read_models: [Descriptor.t()]}
  def artifacts(app) do
    state = state(app)
    %{commands: state.commands, read_models: state.read_models}
  end

  @doc false
  @spec state(module()) :: map()
  def state(app) do
    case :persistent_term.get({@key, app}, nil) do
      nil -> refresh(app)
      state -> state
    end
  end

  @doc false
  @spec refresh(module()) :: map()
  def refresh(app) do
    config = app.config()
    {localization, message_catalog} = localization_config(app, config)
    Cratis.Arc.Tenancy.validate!(config)
    Cratis.Arc.Switching.validate!(config)
    descriptors = discover(config)
    Cratis.Arc.CallerIdentity.validate_tenancy!(descriptors, config)
    commands = Enum.filter(descriptors, &(&1.kind == :command))
    read_models = Enum.filter(descriptors, &(&1.kind == :read_model))
    opts = [route_prefix: config[:route_prefix], segments_to_skip: config[:segments_to_skip]]

    command_routes = Map.new(commands, &{Descriptor.command_route(&1, opts), &1})

    query_routes =
      for d <- read_models,
          q <- d.queries,
          into: %{},
          do: {Descriptor.query_route(d, q, opts), {d, q}}

    query_names =
      for d <- read_models, q <- d.queries, into: %{}, do: {Descriptor.query_name(d, q), {d, q}}

    availability = Cratis.Arc.Availability.build(config, commands, read_models)

    rehearsals =
      Cratis.Arc.Rehearsals.build!(config[:rehearsals],
        policies: config[:policies],
        availability: if(config[:availability], do: availability.definition)
      )

    {query_routes, query_names} = built_in_queries(config, opts, query_routes, query_names)

    ensure_unique!(commands, opts, &Descriptor.command_route(&1, opts), "command")

    ensure_unique!(
      for(d <- read_models, q <- d.queries, do: {d, q}),
      opts,
      fn {d, q} -> Descriptor.query_route(d, q, opts) end,
      "query"
    )

    modules = candidate_modules(config)

    state = %{
      config: config,
      localization: localization,
      message_catalog: message_catalog,
      commands: commands,
      read_models: read_models,
      roles: Cratis.Arc.Role.modules(modules),
      command_routes: command_routes,
      query_routes: query_routes,
      query_names: query_names,
      availability: availability,
      rehearsals: rehearsals,
      identity_provider: identity_provider(config, modules),
      users_providers: implementing(modules, Cratis.Arc.Identity.UsersProvider),
      tenants_providers: implementing(modules, Cratis.Arc.Identity.TenantsProvider)
    }

    Cratis.Arc.AuthorizationManifest.declared(state)

    :persistent_term.put({@key, app}, state)
    state
  end

  defp localization_config(app, config) do
    case :persistent_term.get({@key, app}, nil) do
      nil ->
        {Policy.build!(config[:localization]),
         Catalog.build!(Keyword.get(config, :message_catalogs, []))}

      state ->
        {state.localization, state.message_catalog}
    end
  end

  # The `/.cratis/availability` observable, present when the application configured availability.
  defp built_in_queries(config, opts, routes, names) do
    if config[:availability] do
      descriptor = Cratis.Arc.Availability.Parts.descriptor()
      [query] = descriptor.queries

      {Map.put(routes, Descriptor.query_route(descriptor, query, opts), {descriptor, query}),
       names
       |> Map.put(Descriptor.query_name(descriptor, query), {descriptor, query})
       |> Map.put("ObserveAvailableParts", {descriptor, query})}
    else
      {routes, names}
    end
  end

  @doc false
  @spec policy(module() | nil, atom()) :: module() | nil
  def policy(nil, _name), do: nil
  def policy(app, name), do: Keyword.get(state(app).config[:policies], name)

  defp candidate_modules(config) do
    case Keyword.fetch(config, :artifacts) do
      {:ok, list} ->
        list

      :error ->
        otp_app = Keyword.fetch!(config, :otp_app)
        Application.load(otp_app)
        Application.spec(otp_app, :modules) || []
    end
  end

  defp discover(config) do
    config
    |> candidate_modules()
    |> Enum.filter(&(Code.ensure_loaded?(&1) and function_exported?(&1, :__arc__, 0)))
    |> Enum.map(& &1.__arc__())
    |> Enum.sort_by(&inspect(&1.module))
  end

  # Modules that declare `@behaviour behaviour`, in a stable order.
  defp implementing(modules, behaviour) do
    modules
    |> Enum.filter(fn module ->
      Code.ensure_loaded?(module) and
        behaviour in (module.module_info(:attributes)[:behaviour] || [])
    end)
    |> Enum.sort_by(&inspect/1)
  end

  defp identity_provider(config, modules) do
    case config[:identity_details] do
      nil ->
        case implementing(modules, Cratis.Arc.Identity.Provider) do
          [] ->
            nil

          [provider] ->
            provider

          many ->
            raise ArgumentError,
                  "Several identity providers found: #{inspect(many)}. Keep one, or name it with the identity_details option."
        end

      explicit ->
        explicit
    end
  end

  defp ensure_unique!(items, _opts, route_fun, kind) do
    items
    |> Enum.group_by(route_fun)
    |> Enum.each(fn
      {_route, [_]} ->
        :ok

      {route, many} ->
        raise ArgumentError,
              "Duplicate Arc #{kind} route #{route}: #{inspect(Enum.map(many, &label/1))}"
    end)
  end

  defp label({d, q}), do: "#{inspect(d.module)}.#{q.name}"
  defp label(d), do: inspect(d.module)

  defmodule Supervisor do
    @moduledoc false
    use Elixir.Supervisor

    require Logger

    def start_link(app, _init_arg),
      do: Elixir.Supervisor.start_link(__MODULE__, app, name: Module.concat(app, Supervisor))

    defp availability_children(app) do
      config = Cratis.Arc.Availability.config(app)

      if config && config[:pubsub] && Code.ensure_loaded?(Phoenix.PubSub),
        do: [{Cratis.Arc.Availability.Listener, app}],
        else: []
    end

    # Remembers which rehearsals are registered with Chronicle, and registers the declared ones at startup.
    defp rehearsal_children(app) do
      if Cratis.Arc.Rehearsals.all(app) == [],
        do: [],
        else: [{Cratis.Arc.Chronicle.Rehearsals, app}]
    end

    @impl true
    def init(app) do
      Cratis.Arc.Application.refresh(app)

      if Cratis.Arc.Rehearsals.development?(app) do
        Logger.warning(
          "#{inspect(app)} is running with development_host: true; rehearsals and availability overrides are accepted as sent."
        )
      end

      Cratis.Arc.Rehearsals.Configuration.report(app)

      children = [
        {Registry, keys: :duplicate, name: Cratis.Arc.Notifier.registry(app)},
        {Registry, keys: :unique, name: Cratis.Arc.Plug.SseHub.registry(app)},
        {Cratis.Arc.Identity.ReplayCache, app},
        {DynamicSupervisor, name: Cratis.Arc.Notifier.subscriptions(app), strategy: :one_for_one}
      ]

      children = children ++ availability_children(app) ++ rehearsal_children(app)

      Elixir.Supervisor.init(children, strategy: :one_for_one)
    end
  end
end
