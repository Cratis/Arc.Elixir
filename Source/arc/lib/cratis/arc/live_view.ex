# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

if Code.ensure_loaded?(Phoenix.LiveView) do
  defmodule Cratis.Arc.LiveView do
    @moduledoc """
    The Arc commands and queries, called in-process from a LiveView.

    LiveView does not use the HTTP contract or generated TypeScript: it calls the same pipelines
    the HTTP host does, so authorization, validation and recording behave identically on both.

        defmodule MyAppWeb.AuthorsLive do
          use MyAppWeb, :live_view
          use Cratis.Arc.LiveView, application: MyApp.Arc

          def mount(_params, _session, socket) do
            {:ok,
             socket
             |> assign_observable(:authors, MyApp.Authors.Listing.Authors, :live_authors)
             |> assign_form(:form, MyApp.Authors.Registration.RegisterAuthor)}
          end

          def handle_event("validate", %{"command" => params}, socket),
            do: {:noreply, validate_form(socket, :form, params)}

          def handle_event("save", %{"command" => params}, socket) do
            case submit_form(socket, :form, params) do
              {:ok, _result, socket} -> {:noreply, put_flash(socket, :info, "Registered")}
              {:error, socket} -> {:noreply, socket}
            end
          end
        end

    ## Who is the caller

    The principal is read from the socket's assigns each time a command or query runs, not once
    at mount, so a signed-out or demoted user is caught on the next call. By default Arc reads
    `assigns.arc_principal`, then `assigns.current_scope.user`, then `assigns.current_user`. Pass
    `principal: {Module, :function}` to `use Cratis.Arc.LiveView` to resolve it your own way; the
    function receives the socket and returns a `Cratis.Arc.Principal`.

    ## Which tenant, and who, from the request

    A LiveView gets the tenant and the forwarded identity the way an HTTP request does. The
    application's configured `tenancy:` resolver and `authentication:` handlers run on the
    headers of the request that opened the socket, and the result is assigned as `arc_tenant`
    (so a command or query runs in that tenant's Chronicle namespace and database) and as the
    caller when the request carried a trusted identity. This is how the Lens extension, an
    ingress or a proxy selects a tenant and a user for a LiveView page, with no code in the page.

    The endpoint must hand the headers to the socket:

        socket "/live", Phoenix.LiveView.Socket,
          websocket: [connect_info: [:x_headers, :uri, session: @session_options]]

    Only `x-` headers reach a LiveView (Phoenix's `:x_headers`), which covers the default
    `x-cratis-tenant-id` and the `x-ms-client-principal*` identity headers; a tenancy resolver on
    another header sees nothing. Without `:x_headers` the tenant is the default one, exactly as
    before. A page that sets `arc_tenant` itself (in `mount/3` or an earlier `on_mount`) wins over
    the resolver. A forwarded identity wins over the `principal:` resolver, and exists only when
    the application trusts forwarded identity headers (`trust_forwarded_identity_headers: true` or
    signed forwarding), the same switch as for HTTP.

    The disconnected (static) render of a page has only the headers of the document request.
    Tools such as Lens put theirs on XHR and WebSocket requests, so the static render is for the
    default tenant and the connected render, which loads the data again, is for the selected one.

    ## Observable queries

    `assign_observable/6` keeps an assign current. The subscription is a process that ends with the
    LiveView, and the application must be started (`MyApp.Arc` in your supervision tree).

    `stream_observable/6` keeps a Phoenix stream current instead: after the first emission the browser
    is sent only what was added, replaced and removed (`Cratis.Arc.ChangeSet`). Neither knows where a
    query reads its data from; any source that re-runs the query works.
    """

    import Phoenix.Component, only: [assign: 3]

    import Phoenix.LiveView,
      only: [
        attach_hook: 4,
        connected?: 1,
        stream: 4,
        stream_configure: 3,
        stream_delete: 3,
        stream_insert: 4
      ]

    alias Cratis.Arc.{ChangeSet, CommandResult, QueryResult, Subscription}
    alias Cratis.Arc.LiveView.Form

    @doc false
    defmacro __using__(opts) do
      application = Keyword.fetch!(opts, :application)
      principal = Keyword.get(opts, :principal)

      quote do
        import Cratis.Arc.LiveView
        Module.register_attribute(__MODULE__, :arc_gates, accumulate: true)
        @before_compile Cratis.Arc.LiveView

        on_mount(
          {Cratis.Arc.LiveView, {:default, unquote(application), unquote(principal), __MODULE__}}
        )
      end
    end

    @doc """
    Gates a part of the page on availability, declared once for the whole LiveView.

        gate "open-new", MyApp.Fleet.Packages.Registering.RegisterPackage
        gate :history, {MyApp.Fleet.Packages.Listing.Package, :observe_packages}
        gate :commercial, level: "Fleet.Commercial"

    The first argument names the gate; the second is a command module, `{read_model, query_name}`, or
    `level: path`: a module, feature, sub-feature or slice by the path of its names. A level is available when at
    least one part below it is, as on the client, so a level that is gated or suspended is not.

    A **string** is the name of a `phx-click` (or any other) event. The event is refused before your
    `handle_event/3` runs while the part is not available to the caller, so a handler does not repeat the check, and the
    answer is in `@available[name]` for the template. An **atom** only fills `@available[name]`.

        <.button :if={@available["open-new"]} phx-click="open-new" />
        <.button disabled={not @available["open-new"]} phx-click="open-new" />
        <div :if={@available[:history]}>...</div>

    `@available` is computed again when the page's params change and whenever audiences or suspensions change, so a
    connected page shows and hides live. Hiding and refusing the event are presentation: the command or query still
    decides when it runs.
    """
    defmacro gate(name, part) do
      quote do
        @arc_gates {unquote(name), unquote(part)}
      end
    end

    @doc false
    defmacro __before_compile__(env) do
      gates = env.module |> Module.get_attribute(:arc_gates) |> Enum.reverse()

      quote do
        @doc false
        def __arc_gates__, do: unquote(Macro.escape(gates))
      end
    end

    @doc false
    def on_mount({:default, application, principal, module}, params, session, socket) do
      {:cont, socket} = on_mount({:default, application, principal}, params, session, socket)

      gates =
        if function_exported?(module, :__arc_gates__, 0), do: module.__arc_gates__(), else: []

      socket =
        socket
        |> assign(:arc_gates, gates)
        |> assign(:available, %{})
        |> attach_hook(:arc_gates_events, :handle_event, &gates_event/3)
        |> watch_params()

      {:cont, socket}
    end

    def on_mount({:default, application, principal}, _params, _session, socket) do
      socket =
        socket
        |> assign(:arc_application, application)
        |> assign(:arc_principal_resolver, principal)
        |> assign(:arc_subscriptions, %{})
        |> assign(:arc_streams, %{})
        |> assign(:arc_availability, 0)
        |> assign_request(application)
        |> attach_hook(:arc_query_results, :handle_info, &handle_info/2)

      watch_availability(socket, application)
      {:cont, socket}
    end

    # A router-mounted page decides after mount/3, so the tenant and the caller it assigned there are known. A page
    # that is not mounted at the router cannot hook the params: it calls `refresh_available/1` itself.
    defp watch_params(%{router: nil} = socket), do: socket

    defp watch_params(socket),
      do: attach_hook(socket, :arc_gates_params, :handle_params, &gates_params/3)

    defp gates_params(_params, _uri, socket), do: {:cont, refresh_available(socket)}

    defp gates_event(event, _params, socket) do
      case List.keyfind(socket.assigns.arc_gates, event, 0) do
        {_name, part} -> if available?(socket, part), do: {:cont, socket}, else: {:halt, socket}
        nil -> {:cont, socket}
      end
    end

    @doc """
    Decides `@available` again for the gates of the LiveView. A page mounted at the router gets this done after
    `mount/3` and when its params change; call it yourself after `mount/3` assigns the tenant or the caller when the
    page is not mounted at the router.
    """
    @spec refresh_available(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
    def refresh_available(%{assigns: %{arc_gates: []}} = socket), do: socket

    def refresh_available(socket) do
      available =
        Map.new(socket.assigns.arc_gates, fn {name, part} -> {name, available?(socket, part)} end)

      assign(socket, :available, available)
    end

    # The tenant and the forwarded identity of the request that opened the socket, resolved by
    # the application's own tenancy resolver and authentication handlers.
    defp assign_request(socket, application) do
      case request(socket, application) do
        nil ->
          socket

        conn ->
          config = Cratis.Arc.Application.state(application).config

          forwarded =
            case Cratis.Arc.Authentication.authenticate(conn, config) do
              {:authenticated, %Cratis.Arc.Principal{} = principal} -> principal
              _ -> nil
            end

          socket = assign(socket, :arc_forwarded_principal, forwarded)

          if Map.has_key?(socket.assigns, :arc_tenant) do
            socket
          else
            caller = forwarded || Cratis.Arc.Principal.anonymous()
            assign(socket, :arc_tenant, Cratis.Arc.Tenancy.resolve(conn, caller, config))
          end
      end
    end

    # A connection carrying what the socket knows of the request: its `x-` headers and its URI.
    defp request(socket, application) do
      headers = connect_info(socket, :x_headers)
      uri = connect_info(socket, :uri)

      if is_list(headers) or match?(%URI{}, uri) do
        %Plug.Conn{
          req_headers:
            Enum.map(List.wrap(headers), fn {name, value} -> {String.downcase(name), value} end),
          host: (uri && uri.host) || "",
          query_string: (uri && uri.query) || "",
          private: %{arc_application: application}
        }
      end
    end

    defp connect_info(socket, key) do
      if socket.private[:connect_info] != nil,
        do: Phoenix.LiveView.get_connect_info(socket, key),
        else: nil
    end

    # A connected LiveView re-renders what it hides when audiences or suspensions change.
    defp watch_availability(socket, application) do
      registry = Cratis.Arc.Notifier.registry(application)

      if connected?(socket) and Cratis.Arc.Availability.enabled?(application) and
           Process.whereis(registry) != nil do
        Registry.register(registry, Cratis.Arc.Availability.topic(), nil)
      end
    end

    defp handle_info({:arc_notify, :arc_availability}, socket) do
      socket = assign(socket, :arc_availability, socket.assigns.arc_availability + 1)

      {:halt,
       if(Map.has_key?(socket.assigns, :arc_gates), do: refresh_available(socket), else: socket)}
    end

    defp handle_info({:arc_query_result, key, %QueryResult{} = result}, socket)
         when is_atom(key) do
      case {Map.get(socket.assigns.arc_subscriptions, key),
            Map.get(socket.assigns.arc_streams, key)} do
        {{_pid, _many?}, %{}} ->
          {:halt, snapshot_stream(socket, key, result)}

        {{_pid, many?}, nil} ->
          {:halt, socket |> assign(key, data(result, many?)) |> assign(result_key(key), result)}

        {nil, _stream} ->
          {:cont, socket}
      end
    end

    defp handle_info({:arc_query_changes, key, %ChangeSet{} = change_set}, socket)
         when is_atom(key) do
      case Map.get(socket.assigns.arc_streams, key) do
        %{} = stream -> {:halt, apply_changes(socket, key, stream, change_set)}
        nil -> {:cont, socket}
      end
    end

    defp handle_info(_message, socket), do: {:cont, socket}

    @doc """
    Whether a command or a query is available to the caller, for hiding what they could not use.
    Pass `{read_model, query_name}` for a query. `arguments` are the data it is about.

    This is the same decision the pipeline makes first; hiding is presentation, the server still
    refuses. Use `Cratis.Arc.LiveView.Availability.available/1` in a template.
    """
    @spec available?(
            Phoenix.LiveView.Socket.t(),
            module() | {module(), atom()} | [level: String.t() | [String.t()]],
            map()
          ) :: boolean()
    def available?(socket, part, arguments \\ %{})

    def available?(socket, [level: level], arguments) do
      segments = level_segments(level)
      app = socket.assigns.arc_application
      ctx = context(socket)

      case Cratis.Arc.Availability.parts_under(app, segments) do
        [] ->
          if Cratis.Arc.Availability.any_parts?(app),
            do:
              raise(
                ArgumentError,
                "no module, feature or slice #{inspect(level)} in the application"
              ),
            else: true

        parts ->
          Enum.any?(parts, &(Cratis.Arc.Availability.check_part(ctx, &1.key, arguments) == :ok))
      end
    end

    def available?(socket, part, arguments) do
      ctx = context(socket)

      verdict =
        case part do
          {read_model, name} ->
            descriptor = read_model.__arc__()
            query = Enum.find(descriptor.queries, &(&1.name == name))
            Cratis.Arc.Availability.check_query(ctx, descriptor, query, arguments)

          command ->
            Cratis.Arc.Availability.check_command(ctx, command, arguments)
        end

      verdict == :ok
    end

    defp level_segments(level) when is_binary(level),
      do: String.split(level, [".", "/"], trim: true)

    defp level_segments(level) when is_list(level), do: level

    @doc "Builds the Arc context for the current caller."
    @spec context(Phoenix.LiveView.Socket.t(), keyword()) :: Cratis.Arc.Context.t()
    def context(socket, opts \\ []) do
      application = socket.assigns.arc_application

      Cratis.Arc.context(
        application,
        Keyword.merge([principal: principal(socket), tenant: socket.assigns[:arc_tenant]], opts)
      )
    end

    defp principal(socket) do
      case socket.assigns[:arc_forwarded_principal] do
        %Cratis.Arc.Principal{} = forwarded ->
          forwarded

        nil ->
          case socket.assigns[:arc_principal_resolver] do
            {module, function} -> apply(module, function, [socket])
            nil -> from_assigns(socket.assigns)
          end
      end
    end

    defp from_assigns(%{arc_principal: %Cratis.Arc.Principal{} = principal}), do: principal

    defp from_assigns(%{current_scope: %{user: %{id: _} = user}}), do: from_user(user)
    defp from_assigns(%{current_user: %{id: _} = user}), do: from_user(user)
    defp from_assigns(_), do: Cratis.Arc.Principal.anonymous()

    defp from_user(%{id: id} = user) do
      Cratis.Arc.Principal.new(
        to_string(id),
        to_string(Map.get(user, :name, Map.get(user, :email, id))),
        roles: Map.get(user, :roles, [])
      )
    end

    # Identity

    @doc """
    Assigns the caller's `Cratis.Arc.Identity.Result` (the same data `GET /.cratis/me` serves) under `key`.

    An anonymous caller gets a result with `authenticated?: false`. An application without an
    identity provider gets empty details. Identity is presentation data, never an authorization
    decision; commands and queries authorize themselves.
    """
    @spec assign_identity(Phoenix.LiveView.Socket.t(), atom()) :: Phoenix.LiveView.Socket.t()
    def assign_identity(socket, key \\ :identity) do
      assign(socket, key, identity(socket))
    end

    @doc "The caller's `Cratis.Arc.Identity.Result`."
    @spec identity(Phoenix.LiveView.Socket.t()) :: Cratis.Arc.Identity.Result.t()
    def identity(socket),
      do:
        Cratis.Arc.Identity.resolve(socket.assigns.arc_application, principal(socket),
          tenant: socket.assigns[:arc_tenant]
        )

    # Queries

    @doc """
    Runs a query once and assigns its data to `key`, and the full `Cratis.Arc.QueryResult` to
    `:<key>_result`. A query that fails assigns an empty list or `nil`.
    """
    @spec assign_query(Phoenix.LiveView.Socket.t(), atom(), module(), atom(), map(), keyword()) ::
            Phoenix.LiveView.Socket.t()
    def assign_query(socket, key, read_model, query, args \\ %{}, opts \\ []) do
      {ctx, query_opts} = query_context(socket, opts)
      descriptor = read_model.__arc__()
      q = find_query!(descriptor, query)
      raw = Map.new(args, fn {k, v} -> {Cratis.Arc.Naming.camel(k), v} end)
      result = Cratis.Arc.Pipeline.execute_query(descriptor, q, raw, ctx, query_opts)

      assign_query_result(socket, key, result, q.many?)
    end

    @doc """
    Keeps `key` current: assigns the data now (so the connected render never flashes empty) and
    again whenever the query's watched read models change or its topics are notified. Before the
    socket connects, it is a one-shot read.
    """
    @spec assign_observable(
            Phoenix.LiveView.Socket.t(),
            atom(),
            module(),
            atom(),
            map(),
            keyword()
          ) ::
            Phoenix.LiveView.Socket.t()
    def assign_observable(socket, key, read_model, query, args \\ %{}, opts \\ []) do
      if connected?(socket) do
        descriptor = read_model.__arc__()
        q = find_query!(descriptor, query)
        raw = Map.new(args, fn {k, v} -> {Cratis.Arc.Naming.camel(k), v} end)
        {ctx, query_opts} = query_context(socket, opts)

        case Map.get(socket.assigns.arc_subscriptions, key) do
          nil -> :ok
          {pid, _many?} -> Subscription.stop(pid)
        end

        spec = %{
          owner: self(),
          id: key,
          descriptor: descriptor,
          query: q,
          args: raw,
          ctx: ctx,
          opts: query_opts
        }

        case Subscription.start(socket.assigns.arc_application, spec) do
          {:ok, pid} ->
            subscriptions = Map.put(socket.assigns.arc_subscriptions, key, {pid, q.many?})
            result = Cratis.Arc.Pipeline.execute_query(descriptor, q, raw, ctx, query_opts)

            socket
            |> assign(:arc_subscriptions, subscriptions)
            |> assign_query_result(key, result, q.many?)

          {:error, reason} ->
            raise "Arc could not subscribe to #{inspect(read_model)}.#{query}: #{inspect(reason)}. Is #{inspect(socket.assigns.arc_application)} started in the supervision tree?"
        end
      else
        assign_query(socket, key, read_model, query, args, opts)
      end
    end

    @doc """
    Keeps a Phoenix stream current from an observable query, so the browser is sent only what changed.

    It takes the arguments of `assign_observable/6` and puts the items in the stream `key`, which a
    template renders from `@streams.key` with `phx-update="stream"`. The first emission, and any
    emission that cannot be described as changes (see `Cratis.Arc.Subscription`), replaces the stream;
    after that each change set adds, updates in place and removes the items that changed, and nothing
    is sent when nothing did. The LiveView holds no copy of the list, and `@<key>_result` holds the
    `Cratis.Arc.QueryResult` without its data.

        socket |> stream_observable(:activity, Activity.Queries, :observe_activity, %{}, key: :sequence_number, insert_at: 0)

        <tbody id="activity" phx-update="stream">
          <tr :for={{id, entry} <- @streams.activity} id={id}>...</tr>
        </tbody>

    ## Options

      * `:key` - the identity member of an item, by default the one named `id`. Items are matched by
        it, and the DOM id of an item is `"<stream>-<identity>"`
      * `:dom_id` - a function from an item to its DOM id, instead of the above
      * `:insert_at` - where an added item goes: `-1` (default) appends, `0` puts it first, as the
        newest of a feed

    Every other option goes to the query, like `assign_observable/6`. A query that returns the same
    items in a different order is not a change; one that is ordered by what the caller asks for
    (`:sort_by`, `:page_size`) is sent whole each time. For a list whose order the query decides and
    that changes, use `assign_observable/6`. The query must return a list. Before the socket connects
    this is a one-shot read.
    """
    @spec stream_observable(
            Phoenix.LiveView.Socket.t(),
            atom(),
            module(),
            atom(),
            map(),
            keyword()
          ) :: Phoenix.LiveView.Socket.t()
    def stream_observable(socket, key, read_model, query, args \\ %{}, opts \\ []) do
      {stream_opts, opts} = Keyword.split(opts, [:key, :dom_id, :insert_at])
      descriptor = read_model.__arc__()
      q = find_query!(descriptor, query)

      unless q.many? do
        raise ArgumentError,
              "#{inspect(read_model)}.#{query} returns one item; a stream needs a query that returns a list"
      end

      identity = stream_opts[:key]

      dom_id =
        stream_opts[:dom_id] ||
          (identity && fn item -> "#{key}-#{identity_value(item, identity)}" end)

      socket = if dom_id, do: stream_configure(socket, key, dom_id: dom_id), else: socket
      {ctx, query_opts} = query_context(socket, opts)
      raw = Map.new(args, fn {k, v} -> {Cratis.Arc.Naming.camel(k), v} end)
      result = Cratis.Arc.Pipeline.execute_query(descriptor, q, raw, ctx, query_opts)
      items = data(result, true)

      socket =
        socket |> stream(key, items, reset: true) |> assign(result_key(key), without_data(result))

      if connected?(socket) do
        case Map.get(socket.assigns.arc_subscriptions, key) do
          nil -> :ok
          {pid, _many?} -> Subscription.stop(pid)
        end

        spec = %{
          owner: self(),
          id: key,
          descriptor: descriptor,
          query: q,
          args: raw,
          ctx: ctx,
          opts: query_opts,
          transfer: :changes,
          previous: if(QueryResult.success?(result), do: items),
          key: identity
        }

        case Subscription.start(socket.assigns.arc_application, spec) do
          {:ok, pid} ->
            stream = %{insert_at: stream_opts[:insert_at] || -1}

            socket
            |> assign(
              :arc_subscriptions,
              Map.put(socket.assigns.arc_subscriptions, key, {pid, true})
            )
            |> assign(:arc_streams, Map.put(socket.assigns.arc_streams, key, stream))

          {:error, reason} ->
            raise "Arc could not subscribe to #{inspect(read_model)}.#{query}: #{inspect(reason)}. Is #{inspect(socket.assigns.arc_application)} started in the supervision tree?"
        end
      else
        socket
      end
    end

    defp identity_value(item, key), do: Map.fetch!(item, key)

    defp without_data(%QueryResult{} = result), do: %{result | data: nil}

    # A snapshot replaces the stream: the query failed, or its items cannot be matched, or it is ordered.
    defp snapshot_stream(socket, key, result) do
      socket
      |> stream(key, data(result, true), reset: true)
      |> assign(result_key(key), without_data(result))
    end

    defp apply_changes(socket, key, %{insert_at: insert_at}, %ChangeSet{} = change_set) do
      socket = Enum.reduce(change_set.removed, socket, &stream_delete(&2, key, &1))
      socket = Enum.reduce(change_set.replaced, socket, &stream_insert(&2, key, &1, []))
      Enum.reduce(change_set.added, socket, &stream_insert(&2, key, &1, at: insert_at))
    end

    defp query_context(socket, opts) do
      {context_opts, query_opts} = Keyword.split(opts, [:tenant])
      {context(socket, context_opts), query_opts}
    end

    defp assign_query_result(socket, key, result, many?) do
      socket
      |> assign(key, data(result, many?))
      |> assign(result_key(key), result)
    end

    defp find_query!(descriptor, name) do
      Enum.find(descriptor.queries, &(&1.name == name)) ||
        raise ArgumentError, "#{inspect(descriptor.module)} has no query #{inspect(name)}"
    end

    defp data(%QueryResult{data: data} = result, many?) do
      if QueryResult.success?(result) and data != nil, do: data, else: empty(many?)
    end

    defp empty(true), do: []
    defp empty(false), do: nil

    defp result_key(key), do: String.to_atom("#{key}_result")

    # Commands

    @doc """
    Executes a command through the full pipeline as the current caller.

    Returns `{:ok, result}` when the command succeeded, otherwise `{:error, result}`.
    """
    @spec execute(Phoenix.LiveView.Socket.t(), struct() | {module(), map()}, keyword()) ::
            {:ok, CommandResult.t()} | {:error, CommandResult.t()}
    def execute(socket, command, opts \\ []) do
      {pipeline_opts, context_opts} = Keyword.split(opts, [:validate_only])
      {module, input} = normalize(command)

      result =
        Cratis.Arc.Pipeline.execute_command(
          module,
          input,
          context(socket, context_opts),
          pipeline_opts
        )

      if CommandResult.success?(result), do: {:ok, result}, else: {:error, result}
    end

    defp normalize(%{__struct__: module} = command), do: {module, command}
    defp normalize({module, wire}), do: {module, wire}

    # Forms

    @doc """
    Assigns an empty `Phoenix.HTML.Form` for a command under `key`. Pass `params` to prefill it.
    """
    @spec assign_form(Phoenix.LiveView.Socket.t(), atom(), module(), map()) ::
            Phoenix.LiveView.Socket.t()
    def assign_form(socket, key, command, params \\ %{}) do
      assign(socket, key, Phoenix.Component.to_form(Form.new(command, params), as: :command))
    end

    @doc """
    Validates `params` against the command (authorization, declarative rules, `validate/2`)
    without recording anything, and assigns the form with its errors under `key`.
    """
    @spec validate_form(Phoenix.LiveView.Socket.t(), atom(), map()) :: Phoenix.LiveView.Socket.t()
    def validate_form(socket, key, params) do
      form = socket.assigns[key].source

      form =
        Form.validate(form, params, fn input -> run_validation(socket, form.command, input) end)

      assign(socket, key, Phoenix.Component.to_form(form, as: :command))
    end

    @doc """
    Executes the command with `params` and updates the form under `key`.

    Returns `{:ok, result, socket}` on success, or `{:error, socket}` with the errors on the form.
    """
    @spec submit_form(Phoenix.LiveView.Socket.t(), atom(), map()) ::
            {:ok, CommandResult.t(), Phoenix.LiveView.Socket.t()}
            | {:error, Phoenix.LiveView.Socket.t()}
    def submit_form(socket, key, params) do
      form = socket.assigns[key].source

      case Form.submit(form, params, fn input -> execute(socket, {form.command, input}) end) do
        {:ok, result} ->
          {:ok, result,
           assign(socket, key, Phoenix.Component.to_form(Form.new(form.command), as: :command))}

        {:error, form} ->
          {:error, assign(socket, key, Phoenix.Component.to_form(form, as: :command))}
      end
    end

    defp run_validation(socket, command, input) do
      Cratis.Arc.Pipeline.execute_command(command, input, context(socket), validate_only: true)
    end
  end
end
