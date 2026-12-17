---
title: Limits and gaps
description: What Arc for Elixir does not do yet, where it differs from Arc on .NET, and what is verified, so you can decide whether it fits before you build on it.
---

Arc for Elixir is a source preview. This page states what it does not do, so you can find the edge before you hit it. It makes no claim of parity with Arc on .NET; only the behaviors named as verified have an executable check behind them.

## When this is the wrong fit

- You do not use Chronicle. Arc for Elixir works with Chronicle only; there is no other persistence.
- You need a feature of Arc on .NET that is not listed as present here, for example the controller-based endpoints or a tenant resolver chain.
- You need Cowboy-specific behavior verified. The HTTP behavior is exercised against Bandit.

## What is verified

| Area | Check |
| --- | --- |
| Command and query pipeline, validation, authorization, appends, constraint mapping | The `Source/arc` and sample specs, against Chronicle's in-memory kernel |
| HTTP routes, statuses, correlation, paging, sorting, the `QUERY` method, introspection | The Plug specs |
| The result envelopes, field for field | `Cratis.Arc.EnvelopeTest` pins the exact key sets and types of both |
| Identity: `/.cratis/me`, the details schema, development users and tenants, trusted client principal headers | The identity specs, and the real `IdentityProvider` in the contract run |
| Generated TypeScript: deterministic, strict compilation, runtime behavior with the real client | `ContractTests/run.sh`, including commands, validation, authorization, queries, paging, sorting, `QUERY`, the WebSocket hub and Server-Sent Events |
| UI language negotiation and validation descriptors | Shared v1 conformance vectors and localized Plug/Bandit specs; see [Localization](localization.md) |
| LiveView forms, observable assigns, authorization on every call | The LiveView specs |

Not verified: behavior against a running Chronicle kernel in this repository's CI. The in-memory kernel runs appends and constraints, but not read-model queries. The samples document how to run against a development kernel.

## Where it differs from the HTTP contract

- **Change sets.** Delta and unspecified transfer modes compute the change set on the hub, per subscription, by comparing with the previous emission, so a restart of a subscription starts with a snapshot again. Items are matched on an `id` member (any case); without one, the change set lists additions and removals only and never a replacement. A query that is ordered or paged always sends the snapshot too, because a position matters there.
- **SSE hub control requests are per request.** A subscription runs with the context of the control `POST` that created it, so the tenant of a subscription is the tenant header or cookie of that request, not of the stream. The caller of a control request must be the caller that opened the stream (same principal id), else the answer is 404.
- **Introspection depth.** The catalogs report name, namespace, route, type, documentation summary and a payload or arguments schema. They do not report authorization or per-property validation metadata.
- **Tenancy.** One configured resolver (header, query string, claim, subdomain, fixed or a module, see `Cratis.Arc.Tenancy`) selects the tenant; there is no chain of resolvers, and Arc does not require or enforce a tenant or check membership. A named tenant also selects the Chronicle namespace. `/.cratis/tenants` only lists what your providers return.
- **MongoDB.** `cratis_arc_mongodb` follows the defaults of Arc on .NET (naming policies and plural collection names, the standard UUID representation, UTC dates, concepts as plain values, unknown members ignored, lists never `nil`, `database+tenant`, connection resolution) but is not a port of its driver conventions: documents are structs converted by `Cratis.Arc.MongoDB.Codec`, so there is no `IMongoCollection` injection (a process in the supervision tree and `{ctx, Document}` take its place), no convention packs, class maps or derived-type discriminators, no named sinks, no `TimeOnly`, `TimeSpan` or geo types, no serializer for the legacy Guid representations (a UUID is read as binary subtype 4, or as a string), no resilience or command logging switches, and no `MONGODB-OIDC` access tokens (the Elixir driver has none). See [MongoDB](mongodb.md#what-matches-arc-on-net).
- **Identity cookie.** `/.cratis/me` never sets or reads a `.cratis-identity` cookie.
- **Replay memory.** The signed forwarded-identity and on-behalf-of replay caches live in a process per application and per node. A replay is refused on the node that saw the original only, and verification fails closed if the application is not started.
- **Admission control.** The only request limit is `max_body_bytes`. There are no connection or subscription caps.
- **Rehearsals.** Configuration, access gates, availability presets and overrides, discovery, auditing and the Chronicle event store of a rehearsal follow Arc for .NET. `cratis_arc_mongodb` reads overlay the rehearsal's documents over production's, and writes go to production's collection. Branches are started, managed and entered in code with `Cratis.Arc.Branches`, and `cratis_arc_mongodb` reads overlay them like Arc for .NET; a caller never selects one. There is no SQL read-model store, so there is no SQL overlay. Reactors run in a rehearsal only when the application starts a Chronicle client for it (`Cratis.Arc.Chronicle.Rehearsals.clients/2`); Arc does not start clients on its behalf. There is no per-rehearsal instance registry like .NET's `AddPerRehearsal`; read the configuration with `Cratis.Arc.Rehearsals.Configuration` and build what you need. `Cratis.Arc.LiveView` does not read the rehearsal headers, so a LiveView runs in production; use `Cratis.Arc.context/2` with `rehearsal:` to run in one. Tenant selection is not confirmed by Arc, so the tenant audit actions are never recorded. See [Rehearsals](rehearsals.md).
- **`X-Allowed-Severity`.** Read on commands only, as a number, and capped at `Warning`.

## Authoring limits

- Nested lists (`{:list, {:list, t}}`), enums (`{:enum, [atoms]}`) and derived types (`{:one_of, [modules]}`) are generated for read models; the generated `@field` of a nested list is declared once with `enumerable` true, so the hydration of the inner list is the client's. They are not inferred from struct defaults. Declare nested lists and enums in the model's Chronicle `schema`. A derived type cannot be declared there, so a model that needs one is a plain struct that defines `__arc_types__/0`, or a MongoDB document that declares it in `types:`.
- Availability: no environment switch that grants every audience, no per-level audience records (a source returns the names the caller holds), no condition that reads another provided value, and no MCP filter (Arc for Elixir has no MCP). See [Availability](availability.md).
- A command has one `key` field.
- Sorting uses top-level fields of the model struct, in memory. Page in the database and return a `Cratis.Arc.Page` for large collections.
- `Cratis.Arc.Notifier` reaches subscriptions on one node. Fan out across nodes yourself with `Phoenix.PubSub`.
- `Cratis.Arc.LiveView.stream_observable/6` sends changes for an unordered list that has an identity; an ordered or paged query, or items without an identity, send the whole list again. A watch on a Chronicle read model is one kernel subscription per observer: only MongoDB observers share a change stream.
- The [analyzer](code-analysis/index.md) reads Arc's declarations and the calls the compiler reports, not the logic inside `handle/2`. It cannot tell what a function returns, so it has no rule about result shapes, and it sees a Chronicle call only when it is written as a call to a `Chronicle` module.

## Chronicle behavior to know

- The projection that builds a read model is asynchronous. A query right after a command may not see its effect yet; observable queries and LiveView assigns catch up on their own.
- A returned event needs a `key: true` field, or an explicit `{event_source_id, event}`.

## Next steps

If a gap blocks you, open an issue on [Cratis/Arc.Elixir](https://github.com/Cratis/Arc.Elixir/issues) with the case. Gaps are closed for demonstrated needs.
