---
title: Rehearsals
description: A rehearsal is a stage inside the production deployment where an authorized caller tries things out with its own configuration and availability.
---

Cratis needs one deployment: production. Parts of an application are switched on and off with [availability](availability.md). Some work still needs a stage to try things out: an integration against a partner's test system, or a set of parts switched on to try them.

A rehearsal is that stage inside the production deployment. The application declares it, an authorized caller selects it per request, and every request runs in production unless it asks for a rehearsal. It is the same model as Arc for .NET.

| Facet | What it changes |
| --- | --- |
| Configuration | Values set for the rehearsal; production values apply when none is set |
| Availability | A preset of granted audiences and suspended parts, on top of production |
| Data | An isolated event store, with read models overlaying production's. Not yet in Arc for Elixir, see [Limits and gaps](limits-and-gaps.md) |

The word "environment" is deliberately not used. It names a deployment target, which is exactly what a rehearsal is not.

## Declaring rehearsals

Declare each rehearsal in the configuration of the application:

```elixir
config :my_app, MyApp.Arc,
  rehearsals: [
    [
      name: "Staging",
      description: "Against partners' test systems",
      grants: ["Preview"],
      suspends: ["Payments/Settlement"]
    ]
  ]
```

| Key | Meaning |
| --- | --- |
| `name` | Starts with a letter, followed by up to 31 letters, digits or dashes. Unique without regard to case. `Production` and `Main` are reserved |
| `description` | What the rehearsal is for, shown by tooling |
| `grants` | Audiences every caller holds while in the rehearsal, on top of their real grants |
| `suspends` | Module, feature or slice paths that are suspended in the rehearsal. A suspension can never be overridden |

The application refuses to start with an invalid or reserved name (`Cratis.Arc.Rehearsals.InvalidName`) and with a second rehearsal of the same name (`Cratis.Arc.Rehearsals.Duplicate`).

`GET /.cratis/rehearsals` lists the declared rehearsals for tooling. It follows the `:introspection` setting like the other discovery routes:

```json
[
  {
    "name": "Staging",
    "description": "Against partners' test systems",
    "grants": ["Preview"],
    "suspends": ["Payments/Settlement"]
  }
]
```

## How a request runs in a rehearsal

A request asks for a rehearsal with the `x-cratis-rehearsal` header. Arc resolves it once per request, after authentication: for commands, queries, the `/.cratis` routes, the WebSocket and Server-Sent Events hubs and their control routes.

| Host | What Arc accepts |
| --- | --- |
| Behind AuthProxy (signed forwarded identity enabled) | Only what a verified v3 [forwarded identity proof](authorization-and-identity.md#signed-forwarded-identity) covers. AuthProxy writes the header itself after confirming the selection with the application |
| A development host | The header as sent, so tooling such as Lens can select a rehearsal |
| Any other host | The header when the application allows rehearsal switching and its switching policy allows the caller |

A request that asks for a rehearsal it may not use is refused with `403 Forbidden` and the refusal is logged. It is never silently run in production instead. The `x-cratis-branch` header is never read.

A development host is decided by `development_host:`, `:auto` by default, which is a development host under Mix in `:dev` and never in a release. Set it to `true` or `false` to decide outright.

Code reads the rehearsal from the context:

```elixir
def handle(command, ctx) do
  case Cratis.Arc.Rehearsals.name(ctx) do
    nil -> PartnerApi.live(command)
    _rehearsal -> PartnerApi.sandbox(command)
  end
end
```

Work outside a request, such as a reactor handling an event of a rehearsal, enters one by name: `Cratis.Arc.context(MyApp.Arc, rehearsal: "Staging")`, or `Cratis.Arc.execute(MyApp.Arc, command, rehearsal: "Staging")`.

Commands and queries carry the rehearsal in their telemetry metadata (`rehearsal`) and in the `:arc_rehearsal` `Logger` metadata, see [Observability](observability.md).

## Switching settings

Switching is off by default, so production is safe until the application opens it. Behind AuthProxy two locks must both be open: the operator setting `Rehearsals:Selection:Enabled` in AuthProxy, and the application's own settings below.

```elixir
config :my_app, MyApp.Arc,
  switching: [
    allow_rehearsal_switching: true,
    rehearsal_roles: ["Tester"],
    override_permission: :narrow
  ]
```

| Option | Default | Meaning |
| --- | --- | --- |
| `allow_tenant_switching` | `false` | Callers may switch between the tenants they belong to |
| `allow_rehearsal_switching` | `false` | Callers may select a declared rehearsal |
| `rehearsal_roles` | `[]` | Roles a caller needs to select a rehearsal. Empty lets every authenticated caller select one |
| `override_permission` | `:none` | How far callers may [override availability](availability.md#rehearsal-presets-and-availability-overrides): `:none`, `:narrow` (switch off only) or `:widen` (switch on and off) |
| `override_roles` | `[]` | Roles a caller needs to get `override_permission`. Empty gives it to every authenticated caller |
| `policy` | `Cratis.Arc.Switching.RolesPolicy` | The `Cratis.Arc.Switching.Policy` that decides per caller |

For a decision the settings cannot express, write your own policy. Arc asks it whether a caller may select a given rehearsal and how far the caller may override availability. The application lock, `allow_rehearsal_switching`, is checked before the policy is asked:

```elixir
defmodule MyApp.SwitchingPolicy do
  @behaviour Cratis.Arc.Switching.Policy

  @impl true
  def can_select_rehearsal?(_app, principal, rehearsal),
    do: rehearsal.name == "Staging" and "Tester" in principal.roles

  @impl true
  def override_permission(_app, principal),
    do: if("Tester" in principal.roles, do: :narrow, else: :none)
end
```

## Confirming a selection for AuthProxy

AuthProxy confirms a selection by calling the application with the signed identity of the caller:

```http
GET /.cratis/rehearsals/selectable?purpose=select&rehearsal=Staging
```

```json
{ "rehearsals": ["Staging"], "overridePermission": "narrow" }
```

`purpose` is `select` when the caller selects a rehearsal now and `revalidate` when AuthProxy checks that an earlier selection still holds, so only real changes are audited. The route needs an authenticated caller (401 otherwise), a `purpose` (400 otherwise), answers privately (`no-store, private`), and is served only when `allow_rehearsal_switching` is on or `override_permission` is not `:none`.

After a confirmed selection, AuthProxy writes `x-cratis-rehearsal`, `x-cratis-availability-overrides` and `x-cratis-availability-override-permission` itself and covers them with a v3 forwarded identity proof. Behind AuthProxy, Arc trusts these headers only under that proof: a rehearsal without one is refused, and overrides without one are dropped.

## What `/.cratis/me` reports

`/.cratis/me` adds the current rehearsal and what the caller can switch to the identity:

```json
{
  "id": "...",
  "name": "...",
  "rehearsal": "Staging",
  "switching": { "tenant": "fixed", "rehearsal": "selectable", "user": "fixed", "overrides": "narrow" }
}
```

| Field | Values |
| --- | --- |
| `rehearsal` | The current rehearsal, or `null` for production |
| `switching.tenant` | `selectable` on a development host or with `allow_tenant_switching`, otherwise `fixed` |
| `switching.rehearsal` | `fixed` when no rehearsal is declared, `selectable` when the caller may select one (always on a development host), otherwise `not-allowed` |
| `switching.user` | `selectable` on a development host only. User switching is never possible elsewhere |
| `switching.overrides` | The caller's override permission: `none`, `narrow` or `widen` (always `widen` on a development host) |

## Configuration per rehearsal

A rehearsal often talks to other systems than production, such as a partner's sandbox instead of its live API. Its configuration lives beside the production key, under the `:rehearsals` key of the same OTP application:

```elixir
config :my_app, MyApp.PartnerApi,
  base_url: "https://api.partner.com",
  timeout: 30

config :my_app, :rehearsals,
  Staging: [
    {MyApp.PartnerApi, base_url: "https://sandbox.partner.com"}
  ]
```

The production key is unchanged. A rehearsal always falls back to production: keyword lists and maps are merged key by key, so `Staging` uses the sandbox URL and production's timeout, and a rehearsal that sets nothing behaves like production. Read the configuration of the rehearsal a request runs in, or of any rehearsal by name:

```elixir
Cratis.Arc.Rehearsals.Configuration.get_env(:my_app, MyApp.PartnerApi, ctx)
Cratis.Arc.Rehearsals.Configuration.get_env(:my_app, MyApp.PartnerApi, "Staging")
```

List the keys your integrations read in `rehearsal_configuration:`. When the application starts, Arc logs at information level each of them that has no configuration of its own in a declared rehearsal and uses production's there. It is information only: falling back to production is often what you want.

```elixir
config :my_app, MyApp.Arc, rehearsal_configuration: [MyApp.PartnerApi]
```

## Auditing switching

Switching what a request runs in is audited through the application's `Cratis.Arc.Audit` module:

| Action | Event id | When |
| --- | --- | --- |
| `:rehearsal_selection_confirmed` | 9100 | AuthProxy confirms a selection with `purpose=select` and the caller may select the rehearsal |
| `:rehearsal_selection_refused` | 9101 | AuthProxy confirms a selection with `purpose=select` and the caller may not |
| `:rehearsal_revalidation_refused` | 9102 | AuthProxy revalidates an earlier selection with `purpose=revalidate` and it no longer holds |
| `:tenant_selection_confirmed`, `:tenant_selection_refused`, `:tenant_revalidation_refused` | 9103–9105 | Recorded by a host that confirms tenant selections |
| `:non_default_context_accepted` | 9106 | A host reached directly, on a development host or through the switching policy, runs a request in a rehearsal |
| `:availability_overrides_used` | 9107 | A request carries availability overrides the caller may apply |

Revalidations that still hold are not audited, so only real changes appear. Only a valid rehearsal name is recorded, so a caller cannot write arbitrary text into the audit trail. A failure to record is logged and never fails the request.

The default, `Cratis.Arc.Audit.Logging`, writes each action as an information log entry with the metadata `category: :audit`, `event_id` and `event_name`, emits the telemetry event `[:cratis, :arc, :audit]`, and adds a `cratis.audit` event to the current OpenTelemetry span when the application has `opentelemetry_api`. Every admitted request also tags its span with `cratis.tenant`, `cratis.rehearsal` and `cratis.selection.elevated`, and emits `[:cratis, :arc, :request, :admitted]`.

To send the records somewhere else, implement the behaviour and configure it; call `Cratis.Arc.Audit.Logging.record/1` from yours to keep the default as well:

```elixir
defmodule MyApp.Audit do
  @behaviour Cratis.Arc.Audit

  @impl true
  def record(record) do
    MyApp.AuditTrail.append(record)
    Cratis.Arc.Audit.Logging.record(record)
  end
end

config :my_app, MyApp.Arc, audit: MyApp.Audit
```
