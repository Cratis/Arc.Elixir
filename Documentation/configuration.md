---
title: Configuration reference
description: Reference for every Arc for Elixir application option, the proxy generation settings in mix.exs, and the routes, headers and defaults each of them controls.
---

Options go to `use Cratis.Arc.Application` and are merged under `config :my_app, MyApp.Arc, […]`, so deployment configuration wins.

```elixir
defmodule MyApp.Arc do
  use Cratis.Arc.Application, otp_app: :my_app, segments_to_skip: 1
end

# config/runtime.exs
config :my_app, MyApp.Arc, introspection: :authenticated
```

## Application options

| Option | Default | Meaning |
| --- | --- | --- |
| `otp_app` | required | The OTP application scanned for commands and read models |
| `artifacts` | scan `otp_app` | An explicit list of modules instead of scanning |
| `route_prefix` | `"api"` | First segment of conventional routes |
| `segments_to_skip` | `1` | Leading module-name segments dropped from routes, slice locations and proxy folders |
| `display_names` | `:pascal_case` | How a declared `id:` is shown by `/.cratis/structure` and the event model: `:pascal_case`, `:kebab_case`, `:as_declared` or a function of the id |
| `chronicle` | `[]` | Options passed to every Chronicle call, for example `[client: MyApp.Chronicle]` |
| `authentication` | `[Cratis.Arc.Authentication.FromAssigns]` | `Cratis.Arc.Authentication` handlers, in order |
| `claims_transformations` | `[]` | `Cratis.Arc.ClaimsTransformation` modules, run in order on the authenticated principal. See [Add what the application knows](authorization-and-identity.md#add-what-the-application-knows) |
| `roles_providers` | `[]` | `Cratis.Arc.RolesProvider` modules whose roles are added to the principal's, after the transformations |
| `roles` | `[]` | Roles declared without a `Cratis.Arc.Role` module, each `[name:, description:, carries:, operator_only:]`. Role modules are found like commands |
| `policies` | `[]` | `[name: PolicyModule]` for `Cratis.Arc.Policy` |
| `identity_details` | the single `Cratis.Arc.Identity.Provider` found | The identity provider to use. Without one, `/.cratis/me` is not served |
| `trust_forwarded_identity_headers` | `false` | Let `Cratis.Arc.Authentication.MicrosoftIdentityPlatform` accept the `x-ms-client-principal*` headers. Unsigned, only behind an authenticating ingress; required for the two options below |
| `forwarded_identity` | `[enabled: false, audience: "", keys: []]` | Verify the signed `x-cratis-forwarded-identity-signature` envelope with 1 to 8 `[key_id:, secret_base64:]` keys. See [Signed forwarded identity](authorization-and-identity.md#signed-forwarded-identity) |
| `on_behalf_of` | `[enabled: false, issuer: "", audience: "", service: "", clock_skew: 30, signing_keys: []]` | Accept an RS256 assertion that an actor acts for the user, with `[key_id:, public_key_pem:]` keys. See [Acting on behalf of a user](authorization-and-identity.md#acting-on-behalf-of-a-user) |
| `tenant_header` | `"x-cratis-tenant-id"` | Header the `:header` tenancy resolver reads, and the fallback of the `:subdomain` one |
| `tenancy` | `[]` (the header resolver) | How the tenant is resolved: `resolver:` (`:header`, `:query`, `:claim`, `:subdomain`, `:fixed`, `:development` or a module), `header:`, `query_parameter:`, `claim_type:`, `base_domain:` and `tenant_id:`. See [Tenancy](tenancy.md) |
| `development_context` | none | What a development tool is told at `GET /.cratis/context` besides the tenant header: `headers:` (a list of `%{name:, value:, description:}`) and `replace_identity_headers:`. See [Tenancy](tenancy.md) |
| `filters` | `[]` | `Cratis.Arc.Filter` modules: cross-cutting rules that run for every command and query |
| `availability` | not set | `[definition:, audience_source:, suspension_source:, pubsub:]`, see [Availability](availability.md) |
| `rehearsals` | `[]` | The declared rehearsals, `[[name:, description:, available:, authorize:, overrides:, grants:, suspends:, chronicle:]]`, see [Rehearsals](rehearsals.md) |
| `switching` | `[]` (everything off) | What callers may switch: `allow_tenant_switching:`, `allow_rehearsal_switching:` and `policy:`. See [Switching settings](rehearsals.md#switching-settings) |
| `development_host` | `false` | Set to `true` in `config/dev.exs` to accept rehearsals and availability overrides as sent. Mix `:dev` no longer enables it, and `:auto` is rejected. See [Rehearsals](rehearsals.md) |
| `rehearsal_configuration` | `[]` | Configuration keys of the OTP application that integrations read per rehearsal, reported at startup when a rehearsal has none of its own. See [Configuration per rehearsal](rehearsals.md#configuration-per-rehearsal) |
| `audit` | `Cratis.Arc.Audit.Logging` | The `Cratis.Arc.Audit` module that records switching; `Cratis.Arc.Audit.Chronicle` also appends to Chronicle. See [Auditing switching](rehearsals.md#auditing-switching) |
| `localization` | not set | UI language policy; see [Localization](localization.md) |
| `message_catalogs` | `[]` | Application message catalogs registered at startup; see [Localization](localization.md) |
| `mongodb` | none | The MongoDB options of `cratis_arc_mongodb`, see [MongoDB](mongodb.md) |
| `correlation_header` | `"x-correlation-id"` | Header reused and echoed |
| `max_body_bytes` | `1_000_000` | Request body limit |
| `single_request_subscribe` | `false` | Let the SSE hub GET carry its [first subscription](queries.md#subscribe-in-the-sse-get) |
| `allowed_websocket_origins` | `nil` | Additional trusted origins for single-request SSE subscriptions. `nil` and `[]` add none. A `"*"` entry trusts every `Origin`; list specific origins instead for credentialed requests. Does not change the WebSocket route's behavior. |
| `introspection` | `:authenticated` | Who may read the five discovery routes (commands, queries, identity schema, users, tenants): `:authenticated`, `:anonymous` or `false` to remove them. `/.cratis/me` is unaffected |
| `event_model` | `false` | Serve the event model explorer at `/.cratis/event-model`; opt in, for example in `config/dev.exs`. See [Event model](event-model.md) |
| `event_model_apps` | `[]` | Further OTP applications whose embedded event models the explorer shows |
| `expose_exceptions` | `false` | Include exception messages and stack traces in results. Never enable in production |

## Proxy generation

Set in `mix.exs`, under `arc:`. Without an `output`, nothing is generated.

| Option | Default | Meaning |
| --- | --- | --- |
| `application` | required | The `Cratis.Arc.Application` module |
| `output` | required | The directory to generate into |
| `layout` | `:namespace` | `:namespace` or `:colocated`, see [Vertical slices](vertical-slices.md) |
| `availability_tree` | not set | Path of the generated availability tree file, see [Availability](availability.md) |
| `remove_stale` | `true` | Delete generated files for artifacts that no longer exist |

Add `compilers: Mix.compilers() ++ [:arc]` to generate on compile.

## Plug options

| Plug | Option | Meaning |
| --- | --- | --- |
| `Cratis.Arc.Plug` | `application` | The application module (required) |
| `Cratis.Arc.Plug.SinglePage` | `root` | The directory of the built frontend (required) |
| `Cratis.Arc.Plug.SinglePage` | `index` | Index document; default `"index.html"` |
| `Cratis.Arc.Plug.SinglePage` | `api_prefixes` | Prefixes that are never the SPA; default `["/api/", "/.cratis/"]` |

## Formatter

Add `import_deps: [:cratis_arc]` to `.formatter.exs` so `field`, `authorize` and `response` stay free of parentheses.

## Analyzer options

The compile-time analyzer reads `config :cratis_arc, :analyzer`, separate from the application options above:

```elixir
config :cratis_arc, :analyzer,
  enabled: true,
  segments_to_skip: 1,
  rules: [{"ARCE0003", :off}]
```

See [Code analysis](code-analysis/index.md) for the options, the severities and the rules.
