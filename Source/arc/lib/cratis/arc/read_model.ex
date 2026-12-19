# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.ReadModel do
  @moduledoc """
  A read model container: the module that declares queries over one model type.

  The `model` is any struct, typically a Chronicle read model. Arc reads the TypeScript shape from
  its `schema` (or infers it from the struct defaults of a plain struct), so the model stays a plain
  Chronicle read model.

      defmodule MyApp.Authors.Listing.Authors do
        @moduledoc "Queries over authors."
        use Cratis.Arc.ReadModel, model: MyApp.Authors.Author

        @doc "All authors."
        query :all_authors do
          Cratis.Chronicle.all(MyApp.Authors.Author, ctx.chronicle)
        end

        query :by_id, params: [id: :uuid], many: false do
          Cratis.Chronicle.read_model(MyApp.Authors.Author, id, ctx.chronicle)
        end

        observe :live_authors, watch: [MyApp.Authors.Author] do
          Cratis.Chronicle.all(MyApp.Authors.Author, ctx.chronicle)
        end
      end

  `query/3` and `observe/3` define a function `name(args, ctx)`. In the block, `ctx` is the
  `Cratis.Arc.Context`, `args` the map of declared, converted parameters, and each declared
  parameter is also bound by its name, the way `conn` is in a `Plug.Router` route. The block
  returns `{:ok, value}`, `{:error, results}` or the value itself.

  ## Options of `use Cratis.Arc.ReadModel`

    * `:id` - the read model's own kebab-case name, like the `id:` of a command or an event type;
      the structure and the event model show it instead of the module's last segment
    * `:consumes` - the event types the model is built from when no reducer or projection of the
      application declares them (a model read from the event log, say); the event model draws them
      as what the view consumes
    * `:model` - (required) the struct the queries return

  ## `query` / `observe` options

    * `:params` - keyword list of `name: type`, or `name: {type, optional: true}`. A parameter typed
      `{:caller_identity, :id}` or `{:caller_identity, :user_name}` is filled from the authenticated
      caller, never from the request; see `Cratis.Arc.CallerIdentity`
    * `:many` - the query returns a list (default `true`); Arc applies `page`, `pageSize`,
      `sortBy` and `sortDirection` to lists unless the function returns a `Cratis.Arc.Page`
    * `:authorize` / `:allow_anonymous` - override the module-level declaration
    * `:http_method` - `:get` or `:query` to prefer one in the generated client

  `observe` additionally takes:

    * `:watch` - Chronicle read model modules; the query re-runs when any of them changes
    * `:topics` - `Cratis.Arc.Notifier` topics that re-run the query when notified
  """

  @doc false
  defmacro __using__(opts) do
    model = Keyword.fetch!(opts, :model)
    id = Keyword.get(opts, :id)

    if Keyword.has_key?(opts, :types) do
      raise CompileError,
        file: __CALLER__.file,
        line: __CALLER__.line,
        description:
          "#{inspect(__CALLER__.module)}: the types: option was removed in Arc 2.0. The proxy " <>
            "reads field types from the model's Chronicle schema"
    end

    consumes = Keyword.get(opts, :consumes, [])

    unless is_nil(id) or (is_binary(id) and id =~ ~r/\A[a-z0-9]+(-[a-z0-9]+)*\z/) do
      raise ArgumentError,
            "read model id #{inspect(id)} must be kebab-case, e.g. \"all-authors\""
    end

    quote do
      import Cratis.Arc.ReadModel,
        only: [
          authorize: 1,
          allow_anonymous: 0,
          available: 1,
          query: 2,
          query: 3,
          observe: 2,
          observe: 3
        ]

      Module.register_attribute(__MODULE__, :arc_available, accumulate: true)
      Module.register_attribute(__MODULE__, :arc_queries, accumulate: true)
      Module.register_attribute(__MODULE__, :arc_pending_query, [])
      @arc_model unquote(model)
      @arc_read_model_id unquote(id)
      @arc_consumes unquote(consumes)
      @arc_authorization nil
      @on_definition {Cratis.Arc.ReadModel, :on_definition}
      @before_compile Cratis.Arc.ReadModel
    end
  end

  @doc "Declares who may run every query of the module. See `Cratis.Arc.Authorization`."
  defmacro authorize(requirement) do
    quote do: @arc_authorization(unquote(requirement))
  end

  @doc """
  Declares when every query of the module is available: `available for: "Plus"`. A single query
  declares its own with the `:available` option of `query` and `observe`. See `Cratis.Arc.Availability`.
  """
  defmacro available(lines) do
    quote do: @arc_available(unquote(lines))
  end

  @doc "Allows anonymous callers for every query of the module."
  defmacro allow_anonymous do
    quote do: @arc_authorization(allow_anonymous: true)
  end

  @doc """
  Declares a query `name`. See the module documentation for the options and what the block can
  use.
  """
  defmacro query(name, opts \\ [], do: block),
    do: define(name, opts, false, block, __CALLER__)

  @doc """
  Declares an observable query `name`: it re-runs when a watched read model or topic changes.
  Takes the options of `query/3` plus `:watch` and `:topics`.
  """
  defmacro observe(name, opts \\ [], do: block),
    do: define(name, opts, true, block, __CALLER__)

  defp define(name, opts, observable?, block, caller) do
    # A repeated `:params` would silently drop all but the first (a marker included).
    if length(Keyword.get_values(opts, :params)) > 1,
      do:
        fail!(
          caller,
          name,
          :params,
          "`params:` is given more than once; declare them in one list"
        )

    declared = opts |> Keyword.get(:params, []) |> List.wrap()
    check_caller_identity!(name, declared, caller)
    params = Enum.map(declared, fn {param, _type} -> param end)

    bindings =
      for param <- params do
        quote do
          var!(unquote(Macro.var(param, nil))) = Map.get(var!(args), unquote(param))
          _ = var!(unquote(Macro.var(param, nil)))
        end
      end

    quote do
      @arc_pending_query {unquote(opts), unquote(observable?)}
      def unquote(name)(args, ctx) do
        var!(args) = args
        var!(ctx) = ctx
        _ = var!(args)
        _ = var!(ctx)
        unquote_splicing(bindings)
        unquote(block)
      end
    end
  end

  # A caller-identity parameter is declared exactly as `{:caller_identity, :id | :user_name}`;
  # the marker anywhere else in a declaration (optional, a list, nested) is an error, not ignored.
  defp check_caller_identity!(query, declared, caller) do
    markers = for {param, type} <- declared, match?({:caller_identity, _}, type), do: param
    wires = Enum.map(markers, &Cratis.Arc.CallerIdentity.wire/1)

    for {param, type} <- declared,
        not match?({:caller_identity, _}, type),
        Cratis.Arc.CallerIdentity.wire(param) in wires do
      fail!(caller, query, param, "its name is also declared as a caller-identity parameter")
    end

    if length(Enum.uniq_by(markers, &Cratis.Arc.CallerIdentity.wire/1)) != length(markers),
      do: fail!(caller, query, hd(markers), "a caller-identity name is declared more than once")

    # A query that takes a caller identity binds every argument by its one declared name.
    if markers != [] do
      declared
      |> Enum.reject(fn {_param, type} -> match?({:caller_identity, _}, type) end)
      |> Enum.group_by(fn {param, _} -> Cratis.Arc.CallerIdentity.wire(param) end)
      |> Enum.find(fn {_wire, entries} -> length(entries) > 1 end)
      |> case do
        nil ->
          :ok

        {_wire, [{param, _} | _]} ->
          fail!(caller, query, param, "its name is declared more than once")
      end
    end

    for {param, type} <- declared, mentions_caller_identity?(type) do
      case type do
        {:caller_identity, part} when part in [:id, :user_name] ->
          if Cratis.Arc.CallerIdentity.reserved?(param) do
            fail!(
              caller,
              query,
              param,
              "its name is read from the request by Arc itself (paging, sorting, waiting or culture)"
            )
          end

        _ ->
          fail!(
            caller,
            query,
            param,
            "a caller-identity parameter is declared exactly as {:caller_identity, :id} or " <>
              "{:caller_identity, :user_name}, with no other options"
          )
      end
    end

    :ok
  end

  # Looks at every position of a type, in the declaration's AST or in its evaluated value; no depth
  # limit and no shape is skipped, so an unrecognised form can only be refused, never ignored.
  # Only the atom counts as a marker: a string that mentions it (documentation) is not one.
  @doc false
  def mentions_caller_identity?(:caller_identity), do: true

  def mentions_caller_identity?(term) when is_tuple(term),
    do: term |> Tuple.to_list() |> mentions_caller_identity?()

  def mentions_caller_identity?([head | tail]),
    do: mentions_caller_identity?(head) or mentions_caller_identity?(tail)

  def mentions_caller_identity?(%{} = map),
    do: map |> Map.to_list() |> mentions_caller_identity?()

  def mentions_caller_identity?(_other), do: false

  defp fail!(caller, query, param, reason) do
    raise CompileError,
      file: caller.file,
      line: caller.line,
      description:
        "#{inspect(caller.module)}: query #{inspect(query)} parameter #{inspect(param)} is " <>
          "an invalid caller identity: #{reason}"
  end

  @doc false
  def on_definition(env, kind, name, args, _guards, _body) when kind in [:def] do
    for removed <- [:query, :observe], Module.get_attribute(env.module, removed) != nil do
      raise CompileError,
        file: env.file,
        line: env.line,
        description:
          "#{inspect(env.module)}: @#{removed} was removed in Arc 2.0. Declare the query with " <>
            "#{removed} #{inspect(name)}, params: [...] do ... end"
    end

    case Module.get_attribute(env.module, :arc_pending_query) do
      {opts, observable?} ->
        record(env, name, args, opts, observable?)
        Module.delete_attribute(env.module, :arc_pending_query)

      nil ->
        :ok
    end
  end

  def on_definition(_env, _kind, _name, _args, _guards, _body), do: :ok

  defp record(env, name, args, opts, observable?) do
    if length(args) != 2 do
      raise CompileError,
        file: env.file,
        line: env.line,
        description: "query #{name} must take two arguments, (args, ctx)"
    end

    already = Module.get_attribute(env.module, :arc_queries) || []

    unless Enum.any?(already, fn {n, _, _, _} -> n == name end) do
      doc = Cratis.Arc.Docs.summary(Module.get_attribute(env.module, :doc))
      opts = if is_list(opts), do: opts, else: []
      Module.put_attribute(env.module, :arc_queries, {name, opts, observable?, doc})
    end
  end

  @doc false
  defmacro __before_compile__(env) do
    {namespace, module_name} = Cratis.Arc.Naming.module_parts(env.module)
    id = Module.get_attribute(env.module, :arc_read_model_id)
    name = if id, do: Cratis.Arc.Naming.pascal(id), else: module_name

    module_auth =
      Module.get_attribute(env.module, :arc_authorization) |> Cratis.Arc.Authorization.normalize()

    model = Module.get_attribute(env.module, :arc_model)
    doc = Cratis.Arc.Docs.summary(Module.get_attribute(env.module, :moduledoc))

    queries =
      env.module
      |> Module.get_attribute(:arc_queries)
      |> Enum.reverse()
      |> Enum.map(fn {fun, opts, observable?, qdoc} ->
        build_query(fun, opts, observable?, qdoc, module_auth, env)
      end)

    descriptor = %Cratis.Arc.Descriptor{
      kind: :read_model,
      module: env.module,
      id: id,
      name: name,
      namespace: namespace,
      doc: doc,
      model: model,
      consumes: Module.get_attribute(env.module, :arc_consumes) |> List.wrap(),
      queries: queries,
      availability:
        env.module
        |> Module.get_attribute(:arc_available)
        |> Enum.reverse()
        |> Cratis.Arc.Availability.Declaration.gate(),
      authorization: module_auth
    }

    quote do
      def __arc__, do: unquote(Macro.escape(descriptor))
    end
  end

  defp build_query(fun, opts, observable?, doc, module_auth, env) do
    declared = Keyword.get(opts, :params, [])

    # The declaration as evaluated, so a type that came from an attribute or a function is judged too.
    check_caller_identity!(fun, declared, env)

    caller_identity =
      for {name, {:caller_identity, part}} <- declared, do: {name, part}

    params =
      declared
      |> Enum.reject(fn {_name, type} -> match?({:caller_identity, _}, type) end)
      |> Enum.map(fn
        {name, {type, popts}} -> param(name, type, Keyword.get(popts, :optional, false))
        {name, type} -> param(name, type, false)
      end)

    authorization =
      cond do
        Keyword.has_key?(opts, :authorize) ->
          Cratis.Arc.Authorization.normalize(Keyword.get(opts, :authorize))

        Keyword.get(opts, :allow_anonymous, false) ->
          Cratis.Arc.Authorization.normalize(allow_anonymous: true)

        true ->
          module_auth
      end

    %Cratis.Arc.Descriptor.Query{
      name: fun,
      doc: doc,
      params: params,
      caller_identity: caller_identity,
      many?: Keyword.get(opts, :many, true),
      observable?: observable?,
      watch: Keyword.get(opts, :watch, []),
      topics: Keyword.get(opts, :topics, []),
      http_method: Keyword.get(opts, :http_method),
      route: Keyword.get(opts, :route),
      availability: opts |> Keyword.get(:available) |> query_gate(),
      authorization: authorization
    }
  end

  defp query_gate(nil), do: nil
  defp query_gate(lines), do: Cratis.Arc.Availability.Declaration.gate(lines)

  defp param(name, type, optional?) do
    %Cratis.Arc.Schema.Field{
      name: name,
      type: type,
      nullable?: optional?,
      required?: not optional?
    }
  end
end

defmodule Cratis.Arc.Page do
  @moduledoc """
  A page of results from a query that pages itself, for example a query over a database.

  Return `{:ok, %Cratis.Arc.Page{items: items, total: total}}` from a query and Arc reports the
  `paging` block of the result envelope from it instead of paging a list in memory.
  """
  defstruct items: [], total: 0, page: 0, size: 0

  @type t :: %__MODULE__{
          items: [term()],
          total: non_neg_integer(),
          page: non_neg_integer(),
          size: non_neg_integer()
        }
end
