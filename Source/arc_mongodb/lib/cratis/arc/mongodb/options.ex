# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.MongoDB.Options do
  @moduledoc """
  The MongoDB options of an Arc application.

  They are the `:mongodb` option of the application's configuration, so one place configures Arc
  and its persistence:

      config :my_app, MyApp.Arc,
        mongodb: [
          server: "mongodb://localhost:27017/?replicaSet=rs0",
          database: "library"
        ]

  ## Options

    * `:server` - (required) the connection string. Read it from the environment in
      `config/runtime.exs`; keep credentials out of source control
    * `:database` - (required) the database. A named tenant is a database of its own, see
      `Cratis.Arc.MongoDB.DatabaseNameResolver`
    * `:direct_connection` - connect to the one server given instead of discovering the replica
      set; when unset, the connection string decides. It does not turn a standalone server into a
      replica set, which change streams need
    * `:naming_policy` - `:none` (default), `:camel_case`, `:snake_case`, one of them with
      `pluralize: false` (`{:camel_case, pluralize: false}`) or a module, see
      `Cratis.Arc.MongoDB.NamingPolicy`. The defaults are those of Arc on .NET: members as defined and
      collections in the plural
    * `:database_resolver` - a module implementing `Cratis.Arc.MongoDB.DatabaseNameResolver`
    * `:server_resolver` - a module implementing `Cratis.Arc.MongoDB.ServerResolver`
    * `:connection_resolution` - where to connect and who as, per tenant, see
      `Cratis.Arc.MongoDB.ConnectionResolver`: `connection: resolver`, `identity: resolver` and
      `cache_duration:` in seconds (default `300`)
    * `:collation` - how MongoDB compares strings when it filters, sorts and indexes: a MongoDB collation
      document, `[locale: "en", strength: 2]` by default, which ignores case, so a list sorted by name reads
      "apple, Banana" and not "Banana, apple". It is the collation of MongoDB itself, with every field it has
      (`numericOrdering: true`, `locale: "nb"`, ...), passed to the driver as given. `nil` is MongoDB's own
      binary comparison. A call overrides it with `collation:` (see `Cratis.Arc.MongoDB.find/3`); a lookup of
      one document by its id never uses it, so the `_id` index serves it
    * `:pool_size` - connections per server and identity; default `5`
    * `:ssl_opts` - the options of `:ssl.connect/3` for a connection that uses TLS (a `mongodb+srv://` string, or
      `tls=true`/`ssl=true`). Unset, the server's certificate is verified against the operating system's trusted
      certificate authorities and its host name is checked, which is what `:verify_peer` needs (OTP 26 and later
      refuse to connect without a trust store). Set it for a private authority: `ssl_opts: [verify: :verify_peer,
      cacertfile: "/etc/mongo/ca.pem"]`. It replaces the default, it does not add to it
    * `:tombstones` - where the read models a rehearsal or branch removed are recorded, a module implementing
      `Cratis.Arc.MongoDB.Tombstones`; default `Cratis.Arc.MongoDB.Tombstones.Chronicle`
  """

  alias Cratis.Arc.MongoDB.NamingPolicy

  defstruct server: nil,
            database: nil,
            direct_connection: nil,
            naming_policy: NamingPolicy.None,
            database_resolver: Cratis.Arc.MongoDB.DatabaseNameResolver.Default,
            server_resolver: Cratis.Arc.MongoDB.ServerResolver.Default,
            connection_resolver: [connection: :default, identity: :default],
            cache_duration: 300,
            collation: %{locale: "en", strength: 2},
            pool_size: 5,
            ssl_opts: nil,
            tombstones: Cratis.Arc.MongoDB.Tombstones.Chronicle

  @type t :: %__MODULE__{}

  @doc """
  The validated options of an application.

  Raises `ArgumentError` when `:server` or `:database` is missing, so a misconfigured application
  fails on the first use, not on a later query.
  """
  @spec fetch!(module()) :: t()
  def fetch!(app) do
    raw = Keyword.get(Cratis.Arc.Application.state(app).config, :mongodb)

    if raw == nil do
      raise ArgumentError,
            "#{inspect(app)} has no :mongodb configuration. Set `mongodb: [server: ..., database: ...]` on the application."
    end

    key = {__MODULE__, app, :erlang.phash2(raw)}

    case :persistent_term.get(key, nil) do
      nil ->
        options = build(raw)
        :persistent_term.put(key, options)
        options

      options ->
        options
    end
  end

  @doc false
  @spec build(keyword()) :: t()
  def build(raw) do
    for key <- [:server, :database] do
      unless is_binary(raw[key]) and raw[key] != "",
        do: raise(ArgumentError, "The MongoDB option #{inspect(key)} is required.")
    end

    resolution = Keyword.get(raw, :connection_resolution, [])

    %__MODULE__{
      server: raw[:server],
      database: raw[:database],
      direct_connection: raw[:direct_connection],
      naming_policy: NamingPolicy.resolve(raw[:naming_policy]),
      database_resolver:
        raw[:database_resolver] || Cratis.Arc.MongoDB.DatabaseNameResolver.Default,
      server_resolver: raw[:server_resolver] || Cratis.Arc.MongoDB.ServerResolver.Default,
      connection_resolver: [
        connection: Keyword.get(resolution, :connection, :default),
        identity: Keyword.get(resolution, :identity, :default)
      ],
      cache_duration: Keyword.get(resolution, :cache_duration, 300),
      collation: collation(raw),
      pool_size: raw[:pool_size] || 5,
      ssl_opts: raw[:ssl_opts],
      tombstones: raw[:tombstones] || Cratis.Arc.MongoDB.Tombstones.Chronicle
    }
  end

  @doc false
  # Unset is the default; `nil` turns it off; a keyword or map is a MongoDB collation, with the keys the server knows.
  @spec collation(keyword()) :: map() | nil
  def collation(raw) do
    case Keyword.fetch(raw, :collation) do
      :error -> %__MODULE__{}.collation
      {:ok, nil} -> nil
      {:ok, collation} -> Map.new(collation)
    end
  end
end
