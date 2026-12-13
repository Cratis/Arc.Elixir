---
title: Availability
description: Use Arc for Elixir to gate commands and queries by audience, suspend parts at runtime and let clients hide features the caller cannot use.
---

Availability decides whether a part of the application exists for the caller in front of you. A part is a command or a query; parts are grouped in modules, features and slices. It is the same model as Arc for .NET and Screenplay: audiences, blocks, gates and suspension, written in the same words.

It is one gate and it runs **first**: before binding, `Cratis.Arc.Filter`, authorization and validation. There is no second gating mechanism.

| Decision | Result |
| --- | --- |
| Available | The request continues to authorization and validation. |
| Not available, or unknown | Not authorized, `authorizationFailureReason` `NotAvailable`, HTTP `403`. |
| Suspended | Not authorized, reason `Suspended`, HTTP `403`. |
| The decision could not be made | A retryable error: `isRetryable` is `true`, the result stays authorized, HTTP `503`. |

An unavailable and an unknown decision are reported identically; which gate closed it is logged at debug level and never sent. A store that is down is never reported as a denial.

## The vocabulary

Name a definition in the configuration:

```elixir
config :my_app, MyApp.Arc,
  availability: [
    definition: MyApp.Availability,
    audience_source: MyApp.AudienceSource,
    suspension_source: MyApp.SuspensionSource,
    pubsub: MyApp.PubSub
  ]
```

```elixir
defmodule MyApp.Availability do
  use Cratis.Arc.Availability.Definition

  audience "Plus", "Customers on the Plus package"
  audience "Admin", "Operators"

  block "Paid", "Sold with Plus", for: ["Plus", "Admin"]

  # a gate on a module, a feature or a slice: everything below the namespace
  scope "MyApp.Fleet", with: "Paid"

  # a context value: read lazily, once per request
  value "vessel", MyApp.VesselValue
end
```

## Declaring a gate

A command, a read model, or one query declares its gate with the words of the language. Every line holds.

```elixir
defmodule MyApp.Fleet.Vessels.DockVessel do
  use Cratis.Arc.Command
  available for: ["Plus", "Admin"], not: "Preview", with: "Reported"
  available when: MyApp.HasPaidInvoice
end
```

* `for:` an audience, or a list of which one is enough
* `not:` an audience, or a list of which none may be held
* `with:` a named block
* `when:` a condition: restricted data from `Cratis.Arc.Availability.Condition`, shared with other languages, or a module implementing that behaviour for anything else

```elixir
available when: Cratis.Arc.Availability.Condition.equal("vessel.package", "Plus")
available when: Cratis.Arc.Availability.Condition.equal("arguments.vesselId", "v-17")
```

On a read model `available` gates every query of the module; the `available:` option of `query` or `observe` gates one query. Module, feature and slice come from `Cratis.Arc.Descriptor.slice_location/2`, the same as in generated proxies.

A condition reads `tenant`, `identity.user`, `arguments.<name>` (what the part is about, by its wire name, camelCase) and `<name>.<path>` of a provided value. The tenant and the identity always come from the server; arguments never replace them.

## Three values

An expression is available, unavailable or unknown. Only available opens a gate. An absent value is unknown, for every operator, including not-equal; so is an audience that could not be decided. A value is read at most once per request. `Cratis.Arc.Availability.Engine` is a port of the .NET engine and passes the shared conformance cases.

## Audiences: granted and withdrawn

Implement `Cratis.Arc.Availability.AudienceSource` over your storage: `grants(subject)` returns the names of the audiences the tenant and user hold. A grant for an audience the definition does not declare never matches. `Cratis.Arc.Availability.Memory` is a complete source for specifications and samples (`grant/2`, `withdraw/2`).

## Parts: suspended and resumed

Implement `Cratis.Arc.Availability.SuspensionSource`: `suspended/0` returns paths. A path is a module (`"Fleet"`), a feature (`"Fleet/Vessels"`), a slice (`"Fleet/Vessels/Dock"`), or the full name of a part (a command's module, a query as `Module.QueryName`; the module name suspends all its queries). A suspension is decided before any gate. `Memory.suspend/1` and `Memory.resume/1` do it in memory.

When a source changes, call `Cratis.Arc.Availability.changed/1`. Open sessions decide again, on every node when `:pubsub` (a `Phoenix.PubSub`) is configured.

## The client: `/.cratis/availability`

An observable query that lists what is not available to the caller:

```json
{ "unavailable": [ { "name": "MyApp.Fleet.Vessels.DockVessel", "module": "Fleet", "feature": "Vessels", "slice": "Dock", "reason": "NotAvailable" } ] }
```

It emits the current answer, and again whenever audiences or suspensions change. `?part=<name>&arguments=<json>` asks about one part and the data it is about. Generated proxies carry `static readonly part`, so a client knows what to ask about. A decision that cannot be made is a retryable error for the query, never a list.

## Rehearsal presets and availability overrides

What a request sees is layered, and each layer is applied on top of the one before:

1. The gates and the grants the caller really holds.
2. The preset of the [rehearsal](rehearsals.md) the request runs in: the audiences it grants and the parts it suspends.
3. The availability overrides the caller sends with the request.

Suspensions are never overridable. A part suspended by the suspension source or by the rehearsal preset stays suspended whatever the overrides say. Sources can also grant and suspend for one rehearsal: the audience source gets the rehearsal in the subject (`%{tenant:, user:, rehearsal:, application:}`), and a suspension source may implement `suspended_in/1`, which gets the rehearsal's name. `Cratis.Arc.Availability.Memory` does both:

```elixir
Cratis.Arc.Availability.Memory.grant({:rehearsal, "Staging"}, "Preview")
Cratis.Arc.Availability.Memory.suspend_in("Staging", "Payments/Settlement")
```

Overrides belong to one caller and travel with every request in the `x-cratis-availability-overrides` header. Arc never keeps them and they never change what anyone else sees. How far they may change anything is the caller's override permission:

| Permission | Effect |
| --- | --- |
| `none` | Overrides are dropped |
| `narrow` | Audiences and parts can be switched off, never on |
| `widen` | Audiences and parts can be switched on and off |

On a development host a caller may widen. Elsewhere overrides apply only inside a rehearsal that declares `overrides:`, for callers who pass its gates (see [Availability overrides inside a rehearsal](rehearsals.md#availability-overrides-inside-a-rehearsal)), and behind AuthProxy with the permission AuthProxy confirmed and signed. Production always runs as declared. Overrides that cannot be decoded, are encoded against another manifest version, or exceed the permission are dropped and logged; they never fail the request.

### The override encoding

Overrides are encoded against the entries of the application, which `GET /.cratis/availability/model` reports with their version:

```json
{
  "manifestVersion": "69cd5d8b63aa83f5",
  "entries": ["audience:Plus", "audience:Preview", "part:Fleet", "part:Fleet/Billing"]
}
```

The entries are the declared audiences sorted ordinal and prefixed `audience:`, followed by every module, feature and slice path sorted ordinal and prefixed `part:`. The version is the first 16 lowercase hexadecimal characters of the SHA-256 of the entries joined by a line feed, encoded as UTF-8.

The header value is `v1.<manifestVersion>.<bits>`. Every entry gets two bits in entry order, packed least significant bit first into bytes: `00` none, `01` on, `10` off, `11` reserved. The bytes are base64url encoded without padding, and trailing zero bytes may be left out. Switching `Plus` on and `Fleet/Billing` off for the entries above gives the byte `0x81`:

```text
x-cratis-availability-overrides: v1.69cd5d8b63aa83f5.gQ
```

A path covers everything beneath it, and off wins over on. `Cratis.Arc.Availability.Overrides` encodes and decodes the text, for a client written in Elixir or a spec.

## Exploring availability while developing

A tool such as Lens reads the shape and the declarations of the application from two discovery routes, the same as Arc for .NET, and switches availability for its own requests by sending overrides:

- `GET /.cratis/structure` answers the modules, features, sub-features and slices, each with a `path` of its names joined by `/`, and the commands and read models of each slice. It does not need availability.
- `GET /.cratis/availability/model` answers the audiences and blocks of the definition, `manifestVersion` and `entries`, which overrides are encoded against, and the overrides of the request as far as the caller may apply them.

Both follow the `:introspection` setting like the catalogs. The model is served when the application configured availability.

Earlier versions switched overrides for the whole application with `POST /.cratis/availability/overrides` and the `development_tools` option. They are gone: send the overrides with each request instead.

## LiveView

Declare what a page gates once, with `gate/2`, and read the answer in the template:

```elixir
defmodule MyAppWeb.VesselsLive do
  use MyAppWeb, :live_view
  use Cratis.Arc.LiveView, application: MyApp.Arc

  gate "dock", MyApp.Fleet.Vessels.DockVessel
  gate :history, {MyApp.Fleet.Vessels.Listing.Vessel, :observe_vessels}

  def handle_event("dock", _params, socket), do: {:noreply, push_patch(socket, to: ~p"/vessels/dock")}
end
```

```heex
<.button :if={@available["dock"]} phx-click="dock" />
<.button disabled={not @available["dock"]} phx-click="dock" />
<section :if={@available[:history]}>...</section>
```

- The first argument names the gate; the second is a command module, `{read_model, query_name}`, or `level: path`, a module, feature, sub-feature or slice by the path of its names. A level is available when at least one part below it is, the same rule the client's availability tree uses, so a level that is gated or suspended is not. A path the application does not have raises, so a typo is not an answer.
- **A string** names an event. While the part is not available to the caller the event is refused before your `handle_event/3`, so the handler does not check again. `@available["dock"]` tells the template.
- **An atom** only fills `@available[name]`, for a section that has no event.
- `@available` is decided after `mount/3` and when the params change (a page mounted at the router), and again whenever audiences or suspensions change, so a connected page shows and hides live. A page that is not mounted at the router calls `Cratis.Arc.LiveView.refresh_available/1` after `mount/3` assigns the tenant and the caller.

`:if` removes the element, and `disabled` keeps it. Hiding and refusing the event are presentation; the command or query still refuses when it runs.

For one-off checks, `Cratis.Arc.LiveView.available?/3` asks the same gate, and the function component still works:

```heex
<Cratis.Arc.LiveView.Availability.available socket={@socket} version={@arc_availability} command={MyApp.Fleet.Vessels.DockVessel}>
  <button phx-click="dock">Dock</button>
</Cratis.Arc.LiveView.Availability.available>
```

## The availability tree

Clients ask about a module, a feature, a sub-feature or a slice as well as about a command or query. The server lists only the parts that are not available, and a gate or suspension on a level closes every part below it, so a client derives a level from its parts: it is available when at least one part below it is. For that it needs the structure of the application. Pass `--availability-tree` to `mix arc.gen.proxies`, or set `arc: [availability_tree: "assets/src/arc/availability.ts"]` in `mix.exs`:

```typescript
export const availability = {
    Fleet: {
        Vessels: {
            Dock: { DockVessel: 'Fleet.Vessels.Dock.DockVessel' }
        }
    }
} as const;
```

The levels are the slice location the proxies carry (a feature with sub-features, `Commercial.Packages`, is one level for each name), and the leaves are named by what the server reports. `isAvailable` and `reason` are members of every node on the client, so a level or part cannot be named like that; generation stops and says which. It is optional, and `--check` reports it out of date like the proxies. React clients pass it to `useAvailability`. See `Cratis.Arc.Availability.Tree`.

## The manifest

`Cratis.Arc.Availability.Manifest.build/1` (and `to_json/1`) writes the `cratis-availability-manifest` file, version 1, that every Arc implementation shares; `decode/1` reads one, `decide/3` decides a part of it. The shared vectors of Cratis/Arc run in `test/cratis/arc/availability_conformance_test.exs` against pinned copies in `test/support/availability`.
