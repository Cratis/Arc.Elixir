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
| Data | An isolated event store, with read models overlaying production's, see [Data](#data) |

The word "environment" is deliberately not used. It names a deployment target, which is exactly what a rehearsal is not.

## Declaring rehearsals

Declare each rehearsal in the configuration of the application:

```elixir
config :my_app, MyApp.Arc,
  policies: [rehearsal_users: MyApp.Policies.RehearsalUsers],
  rehearsals: [
    [
      name: "Staging",
      description: "Against partners' test systems",
      available: [for: "Rehearsers"],
      authorize: :rehearsal_users,
      overrides: [permission: :narrow, available: [for: "Testers"], authorize: :rehearsal_users],
      grants: ["Preview"],
      suspends: ["Payments/Settlement"]
    ]
  ]
```

| Key | Meaning |
| --- | --- |
| `name` | Starts with a letter, followed by up to 31 letters, digits or dashes. Unique without regard to case. `Production` and `Main` are reserved |
| `description` | What the rehearsal is for, shown by tooling |
| `available` | Who the rehearsal is available to, with the words of [`available`](availability.md#declaring) on a command: `for:`, `not:`, `with:` and `when:`, one line or a list of lines that must all hold. See [Who may select a rehearsal](#who-may-select-a-rehearsal) |
| `authorize` | The policy a caller must satisfy: the name of a policy in `policies:` (an atom or a string), `:authenticated`, or `roles:`/`policy:` as `authorize` takes them on a command |
| `overrides` | Who may [override availability](availability.md#rehearsal-presets-and-availability-overrides) inside the rehearsal: `permission:` (`:narrow` switches off only, `:widen` on and off) with its own `available:` and `authorize:` |
| `grants` | Audiences every caller holds while in the rehearsal, on top of their real grants |
| `suspends` | Module, feature or slice paths that are suspended in the rehearsal. A suspension can never be overridden |
| `chronicle` | `[allow_merge: true]` lets Chronicle merge the rehearsal into production. Off by default, see [Data](#data) |

The application refuses to start with an invalid or reserved name (`Cratis.Arc.Rehearsals.InvalidName`), with a second rehearsal of the same name (`Cratis.Arc.Rehearsals.Duplicate`), and with a declaration naming a policy, an audience or a block it does not have, or an unknown key (`ArgumentError`).

`GET /.cratis/rehearsals` lists the declared rehearsals for tooling, with whether the caller may select each (`access`: `selectable`, `not-available` or `forbidden`, also `forbidden` while the application does not allow rehearsal switching). It follows the `:introspection` setting like the other discovery routes and answers privately:

```json
[
  {
    "name": "Staging",
    "description": "Against partners' test systems",
    "grants": ["Preview"],
    "suspends": ["Payments/Settlement"],
    "access": "not-available"
  }
]
```

## How a request runs in a rehearsal

A request asks for a rehearsal with the `x-cratis-rehearsal` header. Arc resolves it once per request, after authentication: for commands, queries, the `/.cratis` routes, the WebSocket and Server-Sent Events hubs and their control routes.

| Host | What Arc accepts |
| --- | --- |
| Behind AuthProxy (signed forwarded identity enabled) | Only what a verified v3 [forwarded identity proof](authorization-and-identity.md#signed-forwarded-identity) covers. AuthProxy writes the header itself after confirming the selection with the application |
| A development host | The header as sent, so tooling such as Lens can select a rehearsal |
| Any other host | The header when the application allows rehearsal switching and the caller passes the rehearsal's gates, see [Who may select a rehearsal](#who-may-select-a-rehearsal) |

A request that asks for a rehearsal it may not use is refused with `403`, a JSON body naming the refusal, and a warning in the log. It is never silently run in production instead. The `x-cratis-branch` header is never read.

```json
{ "refusal": "not-available" }
```

| Refusal | Why | Who to ask |
| --- | --- | --- |
| `not-available` | The rehearsal is not available to the caller | The operator, who grants audiences |
| `forbidden` | The caller does not satisfy the rehearsal's authorization, or the rehearsal declares no gate | The application owner |
| `switching-not-allowed` | The application does not allow rehearsal switching | The application owner |
| `undeclared` | The application declares no such rehearsal, or the header names no possible rehearsal | |
| `not-proven` | Behind AuthProxy, no v3 forwarded identity proof covers the header | |

### Expecting a rehearsal

A client can state the rehearsal it expects to run in with the `x-cratis-expected-rehearsal` header: a rehearsal name, or `production`. Arc checks it once the rehearsal is resolved and allowed, before the request is audited and before any handler runs. If it doesn't match, Arc refuses the request with `409 Conflict` and names the effective rehearsal, so a page loaded in one rehearsal never writes into another after a switch:

```json
{ "refusal": "rehearsal-mismatch", "effective": "production" }
```

Arc ignores case and surrounding whitespace when matching the value. Without the header, the request makes no claim and runs as before. An empty value or a header sent more than once is a mismatch. The header never selects a rehearsal; `x-cratis-rehearsal` does. A refused rehearsal still gets its `403` first. A mismatch on a WebSocket or Server-Sent Events request is refused before the socket upgrades or the stream opens.

Development-host mode is off by default, even under Mix in `:dev`. Opt in for local development:

```elixir
# config/dev.exs
config :my_app, MyApp.Arc, development_host: true
```

Arc logs a startup warning when this setting is enabled because rehearsals and availability overrides are accepted as sent. If your app relied on Mix `:dev` to enable this mode, add the setting above. Remove any explicit `:auto` value; Arc rejects it.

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

## Who may select a rehearsal

Selecting a rehearsal is gated the way commands and queries are: availability first ("is it there for you"), then authorization ("are you allowed"). A caller may select a rehearsal when all of these hold:

1. The application allows rehearsal switching (`allow_rehearsal_switching`, below).
2. Behind AuthProxy, its operator lock `Rehearsals:Selection:Enabled` is open as well.
3. The rehearsal is available to the caller (`available`).
4. The caller satisfies the rehearsal's authorization (`authorize`).

The caller must be authenticated. Its audiences are evaluated as in production: its tenant, user and system grants only. Neither the rehearsal's own preset (`grants`) nor grants an operator gave at rehearsal level count, so a rehearsal never grants access to itself. A rehearsal that declares only one of `available` and `authorize` is decided by that one, and a rehearsal that declares neither cannot be selected outside a development host.

### Availability overrides inside a rehearsal

Outside a development host, [availability overrides](availability.md#rehearsal-presets-and-availability-overrides) apply only inside a rehearsal that declares `overrides`, for callers who pass its `available` and `authorize`. They are evaluated like the gates of the rehearsal itself. Production always runs as declared: overrides sent with a request in production are dropped. A development host lets every caller widen.

### Switching settings

Switching is off by default, so production is safe until the application opens it.

```elixir
config :my_app, MyApp.Arc,
  switching: [allow_rehearsal_switching: true]
```

| Option | Default | Meaning |
| --- | --- | --- |
| `allow_tenant_switching` | `false` | Callers may switch between the tenants they belong to |
| `allow_rehearsal_switching` | `false` | Callers may select a declared rehearsal, as far as its gates let them |
| `policy` | `Cratis.Arc.Switching.GatesPolicy` | The `Cratis.Arc.Switching.Policy` that decides per caller and rehearsal |

The options `rehearsal_roles`, `override_roles` and `override_permission` are deprecated; declare who may select a rehearsal, and who may override availability inside it, on the rehearsal. They are still accepted:

- `rehearsal_roles` (a list of strings or atoms such as `[:Ops]`, or a comma-separated string; blanks are dropped, and `nil` or only blanks adds no requirement) only narrows. Role names are matched exactly, as `authorize roles:` does. Any other value stops the application from starting, and a value that cannot be read at request time refuses the caller. Outside a development host a caller who passes the application lock and the policy must also hold one of the roles, or is refused with `not-permitted`. The rehearsal is left out of `GET /.cratis/rehearsals/selectable`. The roles never open a rehearsal the gates refuse.
- `override_permission` and `override_roles` are ignored and log one startup warning. Overrides are declared on the rehearsal.

For a decision the gates cannot express, write your own policy. Arc asks it whether a caller may select a given rehearsal and how far the caller may override availability inside it. The caller is a production `Cratis.Arc.Context` with the application, principal and tenant. The application lock, `allow_rehearsal_switching`, is checked before the policy is asked, and a policy that raises refuses the caller:

```elixir
defmodule MyApp.SwitchingPolicy do
  @behaviour Cratis.Arc.Switching.Policy

  @impl true
  def access_to(caller, rehearsal) do
    cond do
      "Tester" not in caller.principal.roles -> :forbidden
      rehearsal.name == "Staging" -> :selectable
      true -> :not_available
    end
  end

  @impl true
  def override_permission(caller, _rehearsal),
    do: if("Tester" in caller.principal.roles, do: :narrow, else: :none)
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

`rehearsals` lists only the rehearsals the caller may select. `overridePermission` is the caller's permission inside the rehearsal asked about, and `none` without one. When the caller may not select the rehearsal asked about, `refusal` says why, with the values of a refused request:

```json
{ "rehearsals": [], "overridePermission": "none", "refusal": "not-available" }
```

`purpose` is `select` when the caller selects a rehearsal now and `revalidate` when AuthProxy checks that an earlier selection still holds, so only real changes are audited. The route needs an authenticated caller (401 otherwise), a `purpose` (400 otherwise), answers privately (`no-store, private`), and is served only when `allow_rehearsal_switching` is on.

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
| `switching.overrides` | The override permission the request runs with: `none`, `narrow` or `widen`. Always `none` in production outside a development host, and always `widen` on one |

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

## Data

A rehearsal has its own event store in Chronicle. Its read models overlay production's: a read in the rehearsal sees the rehearsal's own documents over production's, and production never sees the rehearsal's.

### Events

In a rehearsal, `ctx.chronicle` addresses the namespace Chronicle keeps the rehearsal as: the tenant's namespace followed by `~` and the rehearsal's name in lowercase, such as `Default~staging` or `acme~staging`. So:

- The events a command returns are appended to the rehearsal's event store, and Chronicle records the rehearsal in their `EventContext.rehearsal`.
- Read models read through `ctx.chronicle` (`Cratis.Chronicle.read_model/3`, `Cratis.Chronicle.all/2`) read the rehearsal over production.
- Production's event store is never touched.

Before Arc appends in a rehearsal it registers the rehearsal in that namespace with Chronicle, once per client, namespace and rehearsal, with its merge setting. When the application starts it registers every declared rehearsal in the namespace of its Chronicle client, once that client has started; start the client before the Arc application. A failed registration is logged and tried again on the next append. Chronicle registers a rehearsal on its first append anyway, with merging off, so the work goes on.

Merging is off unless the rehearsal allows it:

```elixir
rehearsals: [
  [name: "Staging", chronicle: [allow_merge: true]]
]
```

See `Cratis.Arc.Chronicle.Rehearsals`.

### Reactors and reducers

A Chronicle client observes the namespace it was started for. Start one client per declared rehearsal next to your production client, and your reactors and reducers run in each rehearsal as they run in production:

```elixir
chronicle = [connection_string: "chronicle://localhost:35000", event_store: "library"]

children =
  [{Cratis.Chronicle.Client, chronicle}] ++
    Cratis.Arc.Chronicle.Rehearsals.clients(MyApp.Arc, chronicle) ++
    [MyApp.Arc, MyAppWeb.Endpoint]
```

The clients are named after the production client, such as `Cratis.Chronicle.Client.Rehearsals.Staging`. A reactor reads the rehearsal of an event from its event context. Build the Arc context from it to run commands in the event's tenant and rehearsal, and read the rehearsal's configuration with it:

```elixir
def handle(%OrderPlaced{} = event, event_context) do
  partner = Cratis.Arc.Rehearsals.Configuration.get_env(:my_app, MyApp.PartnerApi, event_context)
  :ok = MyApp.PartnerApi.notify(partner, event)

  Cratis.Arc.execute(MyApp.Arc, %MarkNotified{order_id: event.order_id}, event_context: event_context)
  :ok
end
```

A rehearsal the application no longer declares still runs as that rehearsal, with production's configuration. An event of production runs in production, and an event of a branch runs in that branch, see [Branches](#branches).

### Branches

A branch is a temporary fork of the event store for long-running processes and simulations: what is appended in it stays out of production until it is merged. `Cratis.Arc.Branches` starts and manages branches; it is the counterpart of `IBranches` in Arc for .NET:

```elixir
def simulate(ctx, simulation_id, product_id, price) do
  lease = Cratis.Chronicle.Branches.BranchLease.new([hour: 4], [day: 1])
  {:ok, branch} = Cratis.Arc.Branches.start(ctx, "Simulation", simulation_id, lease, tags: ["pricing"])

  Cratis.Arc.execute(MyApp.Arc, %ChangePrice{product_id: product_id, price: price}, branch: branch)
  {:ok, branch}
end
```

- The name says what kind of work the branch holds, and the id is the application's own, unique among the branches with the name. `get/3` finds a branch by them and `get_open/2` lists the open branches with a name.
- The lease is required: there is no default. `renew/1` renews it, `discard/1` ends the branch, and `merge/2` merges its events into its origin and ends it. `merge_rehearsal/3` merges a rehearsal that allows it into production.
- Every function works on the branch catalog of the production namespace of the tenant the context works in.
- A branch started while the work runs in a rehearsal is a branch of that rehearsal and sees the rehearsal, not production. The rehearsal is registered with its merge setting first. `rehearsal:` starts a branch of another rehearsal.
- Work that runs in a branch cannot start another one. `start/5` returns `{:error, %Cratis.Arc.Branches.BranchCannotStartInABranch{}}`.
- A caller never selects a branch: Arc ignores the `x-cratis-branch` header.

Code enters a branch with `Cratis.Arc.Branches.enter/2`, or with the `branch:` option of `Cratis.Arc.context/2`, `Cratis.Arc.execute/3` and `Cratis.Arc.query/5`:

- `ctx.chronicle` addresses the branch's namespace, `{namespace}~main~{branch}` for a branch of production and `{namespace}~{rehearsal}~{branch}` for a branch of a rehearsal. Commands append to the branch, and Chronicle read models read through `ctx.chronicle` read the branch over its origin.
- The work runs in the branch's origin: production, or the rehearsal with its configuration.
- `cratis_arc_mongodb` reads see the branch's read models over its origin's, less what the branch removed. A branch of production reads production as it was when the branch was started, its fork point. A branch of a rehearsal reads the rehearsal under the branch's own documents, where Chronicle keeps what the rehearsal changed or created since the fork out of the branch. See [MongoDB](mongodb.md#rehearsals-and-branches).

```elixir
def simulated_prices(ctx, simulation_id) do
  {:ok, branch} = Cratis.Arc.Branches.get(ctx, "Simulation", simulation_id)
  Cratis.Arc.MongoDB.all({Cratis.Arc.Branches.enter(ctx, branch), Price})
end
```

No reactor runs in a branch unless it opts in for the branch name (`runs_in_branch:`) on a Chronicle client started for the branch with the `:branch` option. Such a reactor builds its context with `Cratis.Arc.context(MyApp.Arc, event_context: event_context)`, which enters the branch the event was appended in. Arc finds the branch in Chronicle's catalog to know its fork point.

## Auditing switching

Switching what a request runs in is audited through the application's `Cratis.Arc.Audit` module:

| Action | Event id | When |
| --- | --- | --- |
| `:rehearsal_selection_confirmed` | 9100 | AuthProxy confirms a selection with `purpose=select` and the caller may select the rehearsal |
| `:rehearsal_selection_refused` | 9101 | AuthProxy confirms a selection with `purpose=select` and the caller may not, or a request of an authenticated caller asks for a rehearsal it may not use |
| `:rehearsal_revalidation_refused` | 9102 | AuthProxy revalidates an earlier selection with `purpose=revalidate` and it no longer holds |
| `:tenant_selection_confirmed`, `:tenant_selection_refused`, `:tenant_revalidation_refused` | 9103–9105 | Recorded by a host that confirms tenant selections |
| `:non_default_context_accepted` | 9106 | A host reached directly, on a development host or through the switching policy, runs a request in a rehearsal |
| `:availability_overrides_used` | 9107 | A request carries availability overrides the caller may apply |

A refused selection or revalidation carries why in `refusal`, with the values of a refused request. Revalidations that still hold are not audited, so only real changes appear. Refused requests of anonymous callers, and headers that name no possible rehearsal, are not audited. Only a valid rehearsal name is recorded, so a caller cannot write arbitrary text into the audit trail. A failure to record is logged and never fails the request.

The default, `Cratis.Arc.Audit.Logging`, writes each action as an information log entry with the metadata `category: :audit`, `event_id` and `event_name`, emits the telemetry event `[:cratis, :arc, :audit]`, and adds a `cratis.audit` event (with `cratis.audit.refusal` for a refusal) to the current OpenTelemetry span when the application has `opentelemetry_api`. Every admitted request also tags its span with `cratis.tenant`, `cratis.rehearsal` and `cratis.selection.elevated`, and emits `[:cratis, :arc, :request, :admitted]`.

To keep the audit trail in Chronicle, configure `Cratis.Arc.Audit.Chronicle`. It records each action with the default and appends it to the event log of the tenant's production namespace, whatever rehearsal the request runs in, as the events of Arc for .NET: `RehearsalSelectionConfirmed`, `RehearsalSelectionRefused` and `RehearsalRevalidationRefused` (with the refusal), `TenantSelectionConfirmed`, `TenantSelectionRefused`, `TenantRevalidationRefused`, `NonDefaultContextAccepted` and `AvailabilityOverridesUsed`. Each has `tenant`, `rehearsal` and `detail`, and the event source is the caller's id or `anonymous`. With `discover: false` or `otp_app:` on the Chronicle client, add `Cratis.Arc.Audit.Chronicle.event_types()` to its `event_types:`.

```elixir
config :my_app, MyApp.Arc, audit: Cratis.Arc.Audit.Chronicle
```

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
