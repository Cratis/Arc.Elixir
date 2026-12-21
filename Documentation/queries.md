---
title: Queries and read models
description: Declare queries over a Chronicle read model with query and observe blocks, take typed parameters, page and sort lists, and push live results to clients.
---

A query reads. In Arc it is a function on a read model module, with typed parameters, optional paging and sorting, and, if you want it, live updates.

## A read model module

`use Cratis.Arc.ReadModel, model: …` names the struct the queries return, normally a [Chronicle read model](/chronicle/clients/elixir/). Declare each query with a `query` or `observe` block. The block returns `{:ok, value}`, `{:error, results}` or the value itself.

```elixir
# From: Samples/phoenix/lib/library/authors/listing/authors.ex
defmodule Library.Authors.Listing.Authors do
  @moduledoc "Queries over authors."

  use Cratis.Arc.ReadModel, model: Library.Authors.Author

  alias Library.Authors.Author

  @doc "All authors."
  query :all_authors, many: true do
    Cratis.Chronicle.all(Author, ctx.chronicle)
  end

  @doc "One author by id."
  query :author_by_id, params: [id: :uuid], many: false do
    Cratis.Chronicle.read_model(Author, id, ctx.chronicle)
  end

  @doc "All authors, kept current: re-runs whenever Chronicle changes an author."
  observe :live_authors, many: true, watch: [Author] do
    Cratis.Chronicle.all(Author, ctx.chronicle)
  end
end
```

Each block defines a function `name(args, ctx)`. Inside the block these are bound, the way `conn` is in a `Plug.Router` route:

- `ctx`, the `Cratis.Arc.Context` of the call
- `args`, the map of declared parameters, already converted
- each declared parameter by its own name, such as `id` above

Pass `ctx.chronicle` to Chronicle calls so the query uses the client Arc was configured with. A `@doc` before the block documents the query.

## Options

| Option | Effect |
| --- | --- |
| `params: [name: type]` | Typed arguments. `name: {type, optional: true}` makes one optional |
| `many: bool` | The query returns a list (default `true`) |
| `authorize:` / `allow_anonymous: true` | Override the module-level `authorize` |
| `http_method: :get \| :query` | Prefer one method in the generated client |
| `route: "/api/…"` | Serve the query at this route instead of the conventional one |
| `available:` | Gate this query alone; see [Availability](availability.md) |
| `watch: [Model]` | (`observe`) re-run when Chronicle changes these read models |
| `topics: [term]` | (`observe`) re-run when `Cratis.Arc.Notifier.notify/2` is called with the topic |

`@doc` becomes the query's summary.

The generated TypeScript takes its field types from the model. A Chronicle read model declares them in its `schema`, so `field :id, :uuid` reaches the client as a UUID. A plain struct has its types inferred from its defaults: a `DateTime` default reads as a date and time, and `""` or `nil` as a string. A plain struct that needs another type, such as a UUID, can `use Cratis.Chronicle.Schema` and declare its fields in a `schema` block.

Arguments arrive converted: `%{id: "…"}` has been cast to the declared type, and a missing required argument or a value of the wrong type is rejected as `malformedRequest` before the block runs.

## Paging and sorting

A list returned by a query is sorted and paged in memory by Arc when the client asks, using `page` and `pageSize` (zero-based) and `sortBy` and `sortDirection`. The result envelope reports `paging` with `totalItems` and `totalPages`.

```shell
curl 'localhost:4000/api/authors/listing/all-authors?page=0&pageSize=10&sortBy=name&sortDirection=desc'
```

Those four parameters are reserved and matched case-insensitively; every other query-string parameter is an argument. `QUERY` requests carry the same in a JSON body:

```json
{ "arguments": {}, "paging": { "page": 0, "pageSize": 10 }, "sorting": { "field": "name", "direction": "desc" } }
```

For a large collection, page in the database instead and return a `Cratis.Arc.Page`. Arc then reports its paging and does not touch the items.

```elixir
{:ok, %Cratis.Arc.Page{items: items, total: total, page: page, size: size}}
```

## Observable queries

An `observe` query is the same function, run again whenever its inputs change, with every result pushed to the client. A client can read it three ways from the same route:

- A plain `GET` returns the current result.
- `Accept: text/event-stream` opens Server-Sent Events, one `data:` message per result.
- A WebSocket upgrade, or the shared hub at `/.cratis/queries/ws`, which carries many subscriptions on one connection.
- The shared Server-Sent Events hub at `/.cratis/queries/sse`: the same protocol and the same many subscriptions on one stream, for clients that cannot or do not want a WebSocket. See [Hubs](#hubs).

The generated React client chooses the WebSocket hub by default; `queryTransportMethod` selects the SSE one.

On the client the choice is two values, `QueryTransportMethod` and `ObservableQueryTransferMode`, which the showcase's toolbar sets:

```tsx
// From: Samples/showcase/frontend/src/main.tsx
const [transport, setTransport] = useState<QueryTransportMethod>(QueryTransportMethod.WebSocket);
```

```tsx
// From: Samples/showcase/frontend/src/main.tsx
const [transferMode, setTransferMode] = useState<ObservableQueryTransferMode>(ObservableQueryTransferMode.Delta);
```

Each subscription is a process under your Arc application, started when the client subscribes and ended when its connection ends. It is `restart: :temporary`, so a failing subscription ends instead of looping; the client resubscribes. This needs `MyApp.Arc` in your supervision tree.

### Hubs

Both hubs speak the same protocol (`Connected`, `Subscribe`, `Unsubscribe`, `QueryResult`, `Unauthorized`, `Error`, `Ping`/`Pong`), with revisions so that a delayed subscribe cannot bring back a subscription that was cancelled. Each subscription goes through the ordinary query pipeline, so authorization, filters and the tenant apply as for a `GET`.

| | WebSocket | Server-Sent Events |
| --- | --- | --- |
| Open | `GET /.cratis/queries/ws` upgrade | `GET /.cratis/queries/sse` streams `data:` events; the first is `Connected` with the connection id |
| Subscribe | a `Subscribe` message | `POST /.cratis/queries/sse/subscribe` with `{connectionId, queryId, revision, request}` |
| Unsubscribe | an `Unsubscribe` message | `POST /.cratis/queries/sse/unsubscribe` with `{connectionId, queryId, revision}` |
| Needs | nothing special | an answer of `404` for an unknown connection or a different caller, `400` for a malformed body |

A browser `WebSocket` and `EventSource` cannot set request headers, so authenticate them with cookies, which an Arc authentication handler or a plug in front of Arc can read; the showcase sample shows one that turns cookies into the identity and tenant headers.

#### Subscribe in the SSE GET

Set `single_request_subscribe: true` on your [Arc application](configuration.md#application-options) to let the first subscription travel with `GET /.cratis/queries/sse?subscribe=<base64url>`. Encode the UTF-8 JSON control payload `{queryId, revision, request}` as base64url, omitting `connectionId`. The first frame is still `Connected`, with `supportsSingleRequestSubscribe: true` when enabled. The subscription uses the caller, tenant and rehearsal of the GET and the ordinary query authorization pipeline. It ends when the stream closes.

A credentialed GET is not preflighted by browsers. An initial subscription is accepted only from the same request scheme, host and port or an explicitly configured `allowed_websocket_origins` entry. Write internationalized hosts as ASCII `xn--` labels, as browsers send them. A request without `Origin` is allowed when `Sec-Fetch-Site` is absent or is one `same-origin`, `same-site` or `none` value; `cross-site`, an unknown value or a repeated or combined header is refused. An untrusted origin gets `403`; a disabled or malformed initial subscription gets `400`; an encoded value over 4 KiB gets `414`. Avoid putting secrets or sensitive arguments in `subscribe`: base64url is not encryption, and URLs may be logged.

If a TLS-terminating proxy connects to your app over HTTP, `conn.scheme` is `http`. The same-origin check then returns `403` for the public `https` origin, even when the host and port match. List the public origin in `allowed_websocket_origins`, or configure scheme rewriting (for example, `Plug.RewriteOn` with `:x_forwarded_proto`) before Arc. Only enable rewriting behind a trusted proxy that strips or replaces client-supplied forwarded headers. Arc's origin check does not read forwarded headers itself.

On the Arc TypeScript client, opt in with `querySingleRequestSubscribe`. The client uses the control POST when `Connected` omits the flag. If the initial GET fails before `Connected`, it retries opening the stream without `subscribe`. The initial subscription needs no instance affinity; control POSTs still must reach the instance that owns the stream.

A subscription's `transferMode` shapes what it receives: `full` sends a snapshot every time, `delta` sends a snapshot first and afterwards only the change set (`added`, `replaced`, `removed`), and without a preference every emission carries both. The change set is computed on the hub, so a source needs nothing extra to support it.

### What triggers a re-run

`watch: [Author]` subscribes to Chronicle's change stream for that read model. For anything else, declare topics and notify them:

```elixir
observe :live_authors, topics: ["authors"] do
  {:ok, MyApp.Authors.list()}
end

# somewhere that changes authors
Cratis.Arc.Notifier.notify(MyApp.Arc, "authors")
```

`Cratis.Arc.Notifier` reaches subscriptions on the same node. To reach every node, broadcast with `Phoenix.PubSub` and call `notify/2` in the receiver on each node.

Re-runs are debounced by 25 ms, so a burst of changes produces one result. Where a change reaches the screen depends on the consumer: a hub sends a snapshot, or the change set when it is asked for `delta`; a LiveView assign is replaced; a LiveView stream is sent the change set. All use `Cratis.Arc.ChangeSet`, so a store only has to say that something changed.

## Run a query from code

```elixir
result = Cratis.Arc.query(MyApp.Arc, Library.Authors.Listing.Authors, :all_authors, %{}, page: 0, page_size: 10)
result.data
```

The result is a `Cratis.Arc.QueryResult`; `Cratis.Arc.QueryResult.to_wire/1` is the HTTP envelope, documented field by field in [Result envelopes](results.md).

## Scope a query to the caller

A parameter typed `{:caller_identity, part}` is filled from the authenticated caller and never from the request:

```elixir
query :my_orders, params: [user_id: {:caller_identity, :id}, status: :string] do
  {:ok, Orders.for_user(user_id, status)}
end
```

- `{:caller_identity, :id}` is the `sub` claim (never `principal.id`); `{:caller_identity, :user_name}` is `preferred_username`, falling back to the principal's name. The value is injected exactly as the principal carries it; whitespace only decides whether it is blank, and a blank value counts as missing.
- The parameter is not a request argument: it is not bound or validated, and it is absent from the structure and the generated proxies. A request value under its name, in any casing, is silently dropped before filters, availability and the query see the arguments.
- A caller without a usable identity (anonymous, not authenticated, or a missing claim) is not authorized: HTTP `403` with `isAuthorized: false`, before paging or argument validation, so a missing argument or a malformed `page` is still `403`. The query does not run. Server-Sent Events and WebSocket subscriptions are refused with `403` before they open, and a hub subscription is answered `Unauthorized`.
- Any other declaration (an unknown part, options, a marker nested in a list or an optional), or a name Arc reads from the request itself (`page`, `pageSize`, `sortBy`, `sortDirection`, `waitForFirstResult`, `waitForFirstResultTimeout`, the culture hint `ui-culture` and its internal twin `_cratisUiCulture`, and the tenant query parameter whichever tenancy resolver is configured) is refused at compile time or when the application registers.

See [Authorization and identity](authorization-and-identity.md#scope-a-query-to-the-caller).

## Next steps

- [LiveView](live-view.md) keeps an assign, or a stream that is sent only the changes, current from an observable query.
- [React and generated proxies](react-proxies.md) turns each query into a typed hook.
