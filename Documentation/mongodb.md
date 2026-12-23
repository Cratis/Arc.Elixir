---
title: MongoDB
description: Store documents in MongoDB with tenant-aware databases, naming conventions, connection resolution and observable queries over change streams.
---

`cratis_arc_mongodb` gives an Arc application document storage with the conventions the rest of Arc expects, as the MongoDB package does on .NET. It does not need Chronicle.

## Read your read models from MongoDB

When Chronicle projects a read model into MongoDB, **read it from MongoDB**, not through the kernel's read-model service. That service answers by key or returns every instance; it has no filter, sort or page, and no change feed. The collection has all of them, and the package gives you the rest:

| You need | You use |
| --- | --- |
| The documents of the tenant | `Cratis.Arc.MongoDB.find/3`, `all/2`, `find_by_id/2`: `{ctx, Document}` picks the tenant's database |
| Filter, sort, page | `find/3` with `sort:`, `limit:`, `skip:`; `page/3` for a `Cratis.Arc.Page` sorted and paged in the database |
| Changes in the browser | `observe ... watch: [Cratis.Arc.MongoDB.watch(Document)]`, over one change stream per database shared by every observer, and [`stream_observable/6`](live-view.md#stream-a-list) in a LiveView |
| Several tenants | the tenant of the request is the database: `database` for the default tenant and `database+tenant` for a named one, which is the database Chronicle projects a tenant's read models into |
| The collection the kernel writes | Nothing to declare: the Chronicle read model module is the document. Its fields come from its `schema` and its collection is its id, which is what the kernel names the collection. Set `database:` to the event store name: the kernel materializes the default tenant into the bare event store name and a named tenant into `<event store>+<tenant>`, which is what Arc resolves |

A read model Chronicle projects is **written only by Chronicle**: read it here, change it with a command that appends an event. Commands that must see their own writes read the event stream, not the collection, because a projection is asynchronous.

## What matches Arc on .NET

The defaults are those of the .NET package, so a service in each language reads and writes the same documents:

| | Arc on .NET | `cratis_arc_mongodb` |
| --- | --- | --- |
| Id | `Id` stored as `_id` | the `:id` field stored as `_id` |
| Members | the naming policy: as defined (default) or camelCase | `:none` (default), `:camel_case`, `:snake_case` or a module |
| Collections | the plural of the type name, in the policy's case (`pluralizeReadModels` is true) | the same: `Books`, `Families`, `ShipStatuses`; `pluralize: false` for the singular |
| Guid | `GuidRepresentation.Standard`, binary subtype 4, also inside `object` | `:uuid` is binary subtype 4; a string is read too. Declare the type: a struct default cannot say it |
| Dates | UTC `DateTime`; `DateOnly` at noon | `:datetime` in UTC to the millisecond, `:date` at noon |
| Concepts | the primitive they wrap | the same, with no wrapper document |
| Unknown members | ignored when reading (`IgnoreExtraElements`) | ignored; absent members take the struct's defaults |
| Collections of items | never `null` when read | `{:list, type}` is never `nil` |
| Default tenant | the bare database name, never a suffixed one | the same, and `Default`, `nil`, `""` and `[NotSet]` are all the default |
| Connection | `IMongoDBClientFactory`, one shared client per server and identity | `{Cratis.Arc.MongoDB, application: App}` in the supervision tree: one pool per server and identity |
| Resolution per tenant | `IMongoDatabaseNameResolver`, `IMongoServerResolver`, connection resolution | `DatabaseNameResolver`, `ServerResolver`, `connection_resolution:` |
| Observation | `Observe` over a change stream shared per database | `Cratis.Arc.MongoDB.watch/1`, the same sharing |

What it does not have is listed in [Limits and gaps](limits-and-gaps.md): convention packs and class maps, derived-type discriminators, named sinks, `TimeOnly`, `TimeSpan` and geo types, the legacy Guid representations, and OIDC tokens.

### Where .NET injects, Elixir supervises

There is no container. A service you would inject there is a process or a value you pass here: the client is `{Cratis.Arc.MongoDB, application: MyApp.Arc}` among the children, started after the Arc application; the options are `config :my_app, MyApp.Arc, mongodb: [...]` (read from the environment in `config/runtime.exs`); the strategies (database naming, server, connection) are modules you name in the options; and the scope of the request is the context you pass, `{ctx, Document}`. For a test, give the application a database of its own (`Cratis.Arc.MongoDB.Test.unique_database/1`).

```elixir
{:cratis_arc_mongodb, "~> 2.11"}
```

Describe the connection on the application, in the showcase sample's `config/runtime.exs`:

```elixir
# From: Samples/showcase/config/runtime.exs
  mongodb: [
    server: System.get_env("MONGODB_URL", "mongodb://localhost:27017/?replicaSet=rs0"),
    database: "samples",
    naming_policy: :camel_case
  ]
```

and start the package after the Arc application:

```elixir
# From: Samples/showcase/lib/samples/application.ex
      [Samples.Store, Samples.Arc, {Cratis.Arc.MongoDB, application: Samples.Arc}] ++
```

Change streams, which [observation](#observe-a-collection) needs, require a replica set or a sharded cluster. A single node started with `--replSet` is enough; the showcase sample's `docker-compose.yml` starts one.

## Options

| Option | Default | |
| --- | --- | --- |
| `server` | none, required | The connection string. Keep credentials out of source control |
| `database` | none, required | The database of the default tenant |
| `naming_policy` | `:none` | `:none`, `:camel_case`, `:snake_case`, one of them with `pluralize: false`, or a module implementing `Cratis.Arc.MongoDB.NamingPolicy`. Collections are plural by default, as on .NET |
| `direct_connection` | the connection string decides | Connect to the one server given instead of discovering the replica set |
| `collation` | `[locale: "en", strength: 2]` | MongoDB's collation for filters, sorts and indexes; the default ignores case. It is the server's own document (`numericOrdering: true`, `locale: "nb"`), passed to the driver as given; `nil` is binary comparison; a call overrides it with `collation:` |
| `database_resolver` | the default naming | A module implementing `Cratis.Arc.MongoDB.DatabaseNameResolver` |
| `server_resolver` | the configured `server` | A module implementing `Cratis.Arc.MongoDB.ServerResolver` |
| `connection_resolution` | none | Where to connect, and as whom, per tenant: [see below](#place-tenants-on-their-own-servers) |
| `pool_size` | `5` | Connections per server and identity |
| `ssl_opts` | system authorities | The `:ssl.connect/3` options of a TLS connection (`mongodb+srv://`, `tls=true`). Unset, the server's certificate is verified against the operating system's trusted authorities and its host name is checked. Set it for a private authority (`ssl_opts: [verify: :verify_peer, cacertfile: "/etc/mongo/ca.pem"]`); it replaces the default |
| `tombstones` | `Cratis.Arc.MongoDB.Tombstones.Chronicle` | Where the read models a [rehearsal](#rehearsals) removed are recorded, a module implementing `Cratis.Arc.MongoDB.Tombstones` |

## Documents

A document is a struct. `use Cratis.Arc.MongoDB.Document` says more than the struct's defaults can.

```elixir
# From: Samples/showcase/lib/samples/mongo_watcher/watcher_item.ex
  use Cratis.Arc.MongoDB.Document, types: [id: :uuid, created_at: :datetime]

  defstruct id: "", name: "", created_at: ~U[1970-01-01 00:00:00Z]
```

Make an id with `Cratis.Arc.new_id/0` (random, UUID v4) or `Cratis.Arc.new_id(:v7)` (time-ordered, which sorts and keeps a collection's index compact); both are stored as a standard UUID. Without `types:`, a field is stored as its value is: `types:` is for what the struct's defaults cannot say, such as a UUID or a date. The generated TypeScript reads the same declared types, so a document used as the `model:` of a read model needs nothing more.

| Type | Stored as |
| --- | --- |
| `:string`, `:integer`, `:float`, `:boolean` | the same |
| `:uuid` | binary, subtype 4 (the standard UUID representation) |
| `:object_id` | `ObjectId`, a 24 character hexadecimal string in the struct |
| `:datetime` | a UTC date time, to the millisecond |
| `:date` | a UTC date time at noon of the day |
| `{:list, type}` | an array, never `nil` when read |
| `:map` | an embedded document |
| a `Cratis.Chronicle.Concept` | the primitive it wraps |
| a struct module | an embedded document |

The `id` field is stored as `_id`. The naming policy names members and collections: with `:camel_case`, `display_name` is `displayName` and `Library.Books.Book` is the collection `books`, in the plural as on .NET (`naming_policy: {:camel_case, pluralize: false}` for `book`); a document can name its own collection with `collection:`. Members the struct does not know are ignored when reading, and members missing from a document take the struct's defaults.

## Use a collection

Every function takes `{ctx, document_module}`: the collection is resolved from the context, so the tenant of the request picks the database.

```elixir
# Illustrative; `Book` is any `Cratis.Arc.MongoDB.Document`
Cratis.Arc.MongoDB.insert({ctx, Book}, %Book{id: Cratis.Arc.new_id(), title: "Dune"})
Cratis.Arc.MongoDB.find({ctx, Book}, %{title: "Dune"}, sort: [published: :desc], limit: 10)
Cratis.Arc.MongoDB.find_by_id({ctx, Book}, id)
Cratis.Arc.MongoDB.update({ctx, Book}, id, %{"$set" => %{title: "Dune Messiah"}, "$inc" => %{copies: 1}})
Cratis.Arc.MongoDB.save({ctx, Book}, book)       # replace, or create
Cratis.Arc.MongoDB.delete({ctx, Book}, id)
Cratis.Arc.MongoDB.count({ctx, Book}, %{copies: %{"$gt" => 0}})
```

In a filter, atom keys are fields of the struct, translated to their stored names and values (a UUID field takes a UUID string), while string keys are raw MongoDB (`"$or"`, `"$text"`, dotted paths). A field the struct does not have raises instead of matching nothing. An insert or save that breaks a unique index (`Cratis.Arc.MongoDB.create_index/3`) returns `{:error, :duplicate}`.

`Cratis.Arc.MongoDB.provide/4` loads a document for a command's `provide/2`, and `Cratis.Arc.MongoDB.page/3` returns a `Cratis.Arc.Page` paged and sorted in the database from what the client asked for:

```elixir
# From: Samples/showcase/lib/samples/mongo_watcher/items/queries.ex
  query :paged, many: true do
    {:ok, Cratis.Arc.MongoDB.page({ctx, WatcherItem}, %{})}
  end
```

## Tenancy

The tenant of the request (see [Tenancy](tenancy.md)) is a database. The default tenant uses `database`; a named tenant `acme` uses `database+acme`, which lines up with the database Chronicle projects read models into when the event store is named like the database. Another convention is a `database_resolver`:

```elixir
defmodule MyApp.TenantDatabases do
  @behaviour Cratis.Arc.MongoDB.DatabaseNameResolver

  @impl true
  def resolve(nil, options), do: options.database
  def resolve(tenant, options), do: tenant <> "_" <> options.database
end
```

Naming a database is not authorizing the caller to use it. Changing the naming of a database in use is a data migration.

## Place tenants on their own servers

`connection_resolution` tells Arc where to connect and as whom, per tenant, using the [connection resolution contract](https://github.com/Cratis/Arc/blob/main/Documentation/connection-resolution-contract.md) shared with the other Arc implementations. There are two slots, `connection` (the connection string and database) and `identity` (user name and password), and each takes `:default`, a rule, an endpoint or a module:

```elixir
connection_resolution: [
  connection: {:template, database: "tenant-{tenant}"},
  identity: {:http, endpoint: "https://platform.example/connections",
                    headers: [{"x-api-key", System.fetch_env!("PLATFORM_KEY")}]},
  cache_duration: 300
]
```

A module implements `Cratis.Arc.MongoDB.ConnectionResolver` and answers `{:ok, %Cratis.Arc.MongoDB.ResolvedConnection{}}`. Answers are cached in memory by purpose and tenant, never by credential, until one minute before their expiry; a connection that fails to authenticate drops its cached answer so the next attempt picks up rotated credentials. Clients are shared per server and identity. A resolved `database` replaces the `database+tenant` naming entirely, including for the default tenant, which resolves as `Default`. An OIDC `accessToken` is refused: the Elixir MongoDB driver has no such mechanism.

## Observe a collection

```elixir
# From: Samples/showcase/lib/samples/mongo_watcher/notes/queries.ex
  observe :watch_all,
    many: true,
    watch: [Cratis.Arc.MongoDB.watch(WatcherNote), Cratis.Arc.MongoDB.watch(WatcherItem)] do
    {:ok, Cratis.Arc.MongoDB.all({ctx, WatcherNote}, sort: [created_at: :asc])}
  end
```

This query watches both the notes and the items, so it re-runs when either changes. Watch only the notes, as `observe_all` in the same module does, to re-run on notes alone.

The query re-runs when the collection changes, with the tenant of each subscription, and the result is pushed over either hub. One database-level change stream is shared by every observer of a database, however many queries watch it; it reopens from its resume token after a failure, tells the observers to run again, and closes when the last observer is gone. A query can watch several collections, and a watch on a collection another query writes to is what lets one change update several lists. Observation says that a collection changed; the query decides what to send. A [LiveView stream](live-view.md#stream-a-list) turns what the query returns into the changes the browser is sent.

`Cratis.Arc.Watch` is the behaviour behind this: any module can be a source of changes for `watch:`.

## Rehearsals and branches

In a [rehearsal](rehearsals.md), a read sees the rehearsal's documents over production's, the way Chronicle projects the read models of a rehearsal. `all`, `find`, `find_one`, `find_by_id`, `count` and `page` overlay the collection; nothing changes in your queries:

- Chronicle keeps the rehearsal's documents in the tenant's database, in a collection named after production's with `~` and the rehearsal's name in lowercase: `books~staging` next to `books`.
- What the rehearsal removed from production's documents it records as tombstones in its own event store database, `{database}+es+{namespace}~{rehearsal}` (the namespace is the tenant, `Default` for the default tenant), collection `branch-tombstones`.
- A read runs as one aggregation: production's documents less the removed ones, the rehearsal's collection over them (`$unionWith`, one document per `_id`, the rehearsal's first), then the filter, sorting and paging of the read.

In a [branch](rehearsals.md#branches), entered with `Cratis.Arc.Branches.enter/2`, a read sees the branch's documents over its origin's:

| Branch of | Layers, nearest first | Collections |
| --- | --- | --- |
| Production | the branch, over production as it was at the branch's fork point | `books~{branch}` |
| A rehearsal | the branch, then the rehearsal | `books~{rehearsal}~{branch}`, `books~{rehearsal}` |

- `{branch}` is the branch's suffix: the first 10 characters of the lowercase base32 SHA-256 of its id (`Cratis.Arc.Branches.suffix/1`).
- For a branch of production, production's documents count only when Chronicle last changed them at or before the fork point (`__lastHandledEventSequenceNumber`). Chronicle copies the version at the fork point into the branch before production changes it.
- A branch records what it removed as tombstones in the collection `branch-tombstones~{branch}` of its origin's event store database: `{database}+es+{namespace}` for a branch of production, `{database}+es+{namespace}~{rehearsal}` for a branch of a rehearsal. A layer's documents also drop what a nearer layer removed.

An observable query in a rehearsal or branch also follows each layer's collection and its tombstones. Requests never run in a branch, so this applies to a subscription your code starts with a context in a branch. Writes, indexes and change streams of your own work on production's collection. When Chronicle's event store databases are named differently, for example with a database prefix, configure `tombstones:` with a module implementing `Cratis.Arc.MongoDB.Tombstones`. Reads need MongoDB 4.4 or later (`$unionWith`).

## Keep Chronicle-backed read models read-only

A read model that a Chronicle projection or reducer builds changes by appending events. A write through its
collection bypasses the events that explain the state, and the next replay replaces it. Write only to documents your
application owns.

`mix arc.read_model_writes` is the check for this, rule `ARCCHR0041`. It reads your source without compiling it and
asks nothing of how you call `Cratis.Arc.MongoDB`:

```bash
mix arc.read_model_writes          # checks lib, or apps/*/lib at an umbrella root
mix arc.read_model_writes lib test
```

```text
lib/library/register_author.ex:14: ARCCHR0041 insert writes to read model Author, which only its Chronicle projection or reducer may change. Append an event instead.
```

It fails with the number of findings, so a CI step can run it as is, and it fails for a path that does not exist.
`--warn` reports the findings and succeeds. End a line with `# arc:disable ARCCHR0041` to accept one.

A module is a Chronicle-backed read model when a `use Cratis.Chronicle.Projections.Projection, model: Model` or
`use Cratis.Chronicle.Reducers.Reducer, model: Model` in any checked file names it, or when it is a model-bound read
model: it uses `Cratis.Chronicle.ReadModels.ReadModel` and declares how events project into it, with `define/1`, a
declaration on the type such as `from_event` or `removed_with_event`, or a field option such as `set_from:`,
`count:` or `children_from:`. Check the projections and the code that writes together. A write is a call of
`insert`, `insert_many`, `save`, `update`, `update_many`, `delete` or `delete_many` of `Cratis.Arc.MongoDB`,
qualified, through an alias or imported, whose scope is `{ctx, Model}`, `MongoDB.collection(ctx, Model)` (also piped)
or a variable bound to either, or whose document is a `%Model{}` literal. Calls in functions, `test` and `setup`
blocks and top-level script code are checked. Reads and writes to documents Chronicle does not back are not reported.

It is a guardrail on statically visible calls, not a security boundary. Models are matched by the last segment of the
module name. It does not follow a scope handed to a function as an argument, a model chosen at runtime, raw
`mongodb_driver` calls or a connection you open yourself. It is a Mix task, not a rule of the
[compile-time analyzer](code-analysis/index.md): the compiler reports a call without its arguments, and the model is
an argument. The same rule exists for .NET
([ARCCHR0041](https://www.cratis.io/arc/backend/csharp/chronicle/code-analysis/arcchr0041/)) and TypeScript.

## Test

```elixir
setup do
  database = Cratis.Arc.MongoDB.Test.unique_database("library")
  # configure `mongodb: [server: url, database: database]`, then
  start_supervised!({Cratis.Arc.MongoDB, application: MyApp.Arc})
  on_exit(fn -> Cratis.Arc.MongoDB.Test.drop_databases(MyApp.Arc, database, ["acme"]) end)
end
```

The package's own tests run against a real MongoDB (`MONGODB_URL`, default `mongodb://localhost:27017/?directConnection=true`) and are skipped when none answers.
