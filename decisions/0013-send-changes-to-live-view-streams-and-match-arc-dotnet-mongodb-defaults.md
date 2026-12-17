---
id: 0013-send-changes-to-live-view-streams-and-match-arc-dotnet-mongodb-defaults
title: Send changes to LiveView streams and match the MongoDB defaults of Arc on .NET
status: accepted
stage: none
class: contract
reversibility: costly
decided: 2026-12-17
decider: Arc.Elixir repository owner
applies-to:
  - Source/arc/**
  - Source/arc_mongodb/**
  - Documentation/**
---

<!-- Copyright (c) Cratis. All rights reserved. -->
<!-- Licensed under the MIT license. See LICENSE file in the project root for full license information. -->

> Amends [0004](0004-serve-observable-queries-from-supervised-processes.md): the comparison that turns two results into a change set is a module of its own, used by the hub and by LiveView, and a subscription can send changes to its owner.

## Context

An application that reads its own documents from MongoDB (the recommended way, since the read models service of the Chronicle kernel offers no queries) needs three things Arc on .NET gives it and Arc for Elixir gave only in part:

- **Observation that reaches the browser as changes.** The hubs computed a change set per subscription, but a LiveView's `assign_observable` replaced the whole list on every change, and the comparison lived inside the hub's session.
- **The same MongoDB conventions.** `cratis_arc_mongodb` named collections in the singular where Arc on .NET names them in the plural (`pluralizeReadModels` defaults to true in its `DefaultNamingPolicy` and `CamelCaseNamingPolicy`), so a service written in each would have used different collections.
- **A way to make an id that sorts.** Arc on .NET has `Guid.CreateVersion7()` beside `Guid.NewGuid()`.

## Decision

- **`Cratis.Arc.ChangeSet` is the one comparison.** It knows nothing of transports or of storage. The hub sends it as `changeSet`; LiveView applies it to a stream. A change set matches items on `id` in any case, or on a `:key` the caller names, and reports no replacements when items have no identity.
- **A subscription can send changes** (`transfer: :changes` in its spec): the first result whole, then `{:arc_query_changes, id, change_set}`, nothing when nothing changed, and the whole result again when the query failed, its items have no identity, or it asks for a sort or a page. It can start from items its owner already has (`previous:`).
- **`Cratis.Arc.LiveView.stream_observable/6`** keeps a Phoenix stream current from that. It is the counterpart of `assign_observable/6`, with the same arguments, and adds `:key`, `:dom_id` and `:insert_at`. Nothing in it names MongoDB or Chronicle: any source that re-runs a query (`watch:`, `topics:`) works.
- **MongoDB follows Arc on .NET.** Collections are named in the plural by default (`pluralize: false` opts out); a naming policy is `:none` (default), `:camel_case` or `:snake_case`; ids are the standard UUID representation (binary subtype 4); unknown members are ignored and lists are never `nil` when read; the default tenant is the bare database name and a named tenant is `database+tenant`. The package keeps its own plural rules (`Cratis.Arc.MongoDB.Pluralizer`), those of Humanizer, which Arc on .NET uses.
- **`Cratis.Arc.new_id(:v7)`** makes a time-ordered UUID.

## Options considered

- **A stream helper that is part of the MongoDB package.** Rejected: LiveView would then depend on one store, and the same helper is wanted for `topics:` and Chronicle watches.
- **Making `assign_observable` stream.** Rejected: an assign holds a value the template can use as a whole (a count, a sorted copy); a stream holds none. They are different promises.
- **Keeping singular collection names.** Rejected: the package says it follows the .NET one, and the two would read different collections for the same type.

## Timeline and scope

Arc for Elixir 2.11, and `cratis_arc_mongodb` 2.11, which is published from 2.11 on at the version of `cratis_arc`.

## Verification

- **Done when:** a LiveView renders, adds, updates in place and removes the items of an observable query through a stream, and sends nothing when nothing changed; a subscription over a real MongoDB change stream sends the change sets.
- **Verify by:** `mix test` in `Source/arc` (`change_set_test.exs`, `live_view_test.exs`) and in `Source/arc_mongodb` against a replica set (`observation_test.exs`, `naming_policy_test.exs`).

## Consequences

Collection names change for applications that used `cratis_arc_mongodb` before this: `Book` was `book` with `:camel_case` and is `books`. The package is a preview and not yet on Hex; use `pluralize: false`, or `collection:`, to keep a name.

A stream cannot show a list ordered by what the caller asks for (a sort or a page changes the position of items): use `assign_observable/6` for that, or order in the template.

There are no `:time` and `:duration` document types (`TimeOnly` and `TimeSpan` on .NET), no geo types, no named sinks and no Guid representation other than the standard one. They are in [Limits and gaps](../Documentation/limits-and-gaps.md).
