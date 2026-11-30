---
id: 0012-declare-queries-with-blocks-and-follow-chronicle-5-declarations
title: Declare queries with blocks and follow the Chronicle 5.0 declarations
status: accepted
stage: none
class: contract
reversibility: costly
decided: 2026-11-30
decider: Arc.Elixir repository owner
applies-to:
  - Source/arc/**
  - Samples/**
  - Documentation/**
---

<!-- Copyright (c) Cratis. All rights reserved. -->
<!-- Licensed under the MIT license. See LICENSE file in the project root for full license information. -->

> Amends [0002](0002-use-macros-descriptors-and-an-explicit-context-for-authoring.md): queries are declared with `query` and `observe` blocks, as 0002 described, instead of the `@query` and `@observe` attributes the code had used.

## Context

Arc 1.x and Chronicle 4.x declared artifacts four different ways: `defstruct`, `schema do field ... end`, module attributes (`@query`, `@observe`, `@handles`) and bare macros (`from`, `pii`, `unique`). Attributes repeated what the function head already said: `@query params: [id: :uuid]` above `def author_by_id(%{id: id}, ctx)`, `@handles Event` above `def handle(%Event{}, ctx)`. Types lost in `defstruct` came back through `types:` options, one on the Chronicle read model and another on the Arc read model. Ids were derived three different ways.

Chronicle 5.0 settles its side: `schema` blocks for event types and read models, handled events read from clause patterns, projections built as `define/1` pipelines, and kebab-case ids derived by default.

## Decision

- **Queries are blocks.** `query :name, opts do ... end` and `observe :name, opts do ... end` define `name(args, ctx)`. Inside the block `ctx`, `args` and each declared parameter are bound by name, the way `conn` is in a `Plug.Router` route. Options are unchanged. `@query` and `@observe` fail compilation with a pointer to the block.
- **One declaration of a field's type.** The proxy generator reads field types from the model's Chronicle `schema`. The `types:` option of `use Cratis.Arc.ReadModel` is removed. A plain struct that needs a type its defaults cannot express uses `Cratis.Chronicle.Schema`; a MongoDB document keeps its own declared types.
- **Arc 2.0 requires Chronicle 5.0** and teaches its declarations in samples and documentation.
- **Upgrading is a rewrite, not a compatibility layer.** `mix arc.upgrade` rewrites an application without compiling it, because 1.x code does not compile against 2.0. It applies Chronicle's 5.0 rewrite, pinning every id that would otherwise change, then Arc's. No deprecated forms are kept.

## Options considered

- **Blocks (chosen).** One declaration per query, no repeated parameter list, matches 0002 and Elixir precedent (`Plug.Router`, Absinthe).
- **Keep attributes and infer parameters from the head pattern.** Rejected: parameter types still need declaring, so the duplication stays.
- **A Spark-based DSL for both libraries.** Rejected: large compile-time dependency and a style foreign to the .NET developers moving across, for tooling benefits not yet needed.
- **Keep deprecated forms for a release.** Rejected: two ways to declare the same thing is what this change removes, and the rewrite covers the move.

## Default if unanswered

Not applicable; accepted.

## Timeline and scope

Arc 2.0, released together with Chronicle 5.0.

## Verification

- **Done when:** the samples, contract tests and documentation use only blocks, schema types and Chronicle 5.0 declarations; `mix arc.upgrade` converts a 1.x read model module.
- **Verify by:** `mix compile --warnings-as-errors`, `mix test`, `mix format --check-formatted` in `Source/arc`, `Source/arc_mongodb` and each sample.

## Consequences

Applications upgrade by running `mix arc.upgrade` and acting on its notices. Generated TypeScript follows the Chronicle schema, so a field typed `:uuid` in the read model is a `Guid` in the proxy without a second declaration.
