---
title: Commands
description: Declare a command's fields, rules and authorization, then decide in handle/2 and let Arc validate, authorize and record the events it returns.
---

A command is a request to change something. In Arc it is one module: the fields of the request, the rules that must hold, and the function that decides. Everything around that decision is Arc's job.

## Declare the request

`use Cratis.Arc.Command` and a `schema` block define the struct. Each `field` has a name, a type and options.

```elixir
# From: Samples/phoenix/lib/library/authors/registration/rename_author.ex
defmodule Library.Authors.Registration.RenameAuthor do
  @moduledoc "Renames an author. Only editors may."

  use Cratis.Arc.Command

  authorize roles: ["editor"]

  schema do
    field :id, Library.Authors.AuthorId, key: true, required: true
    field :name, :string, required: true, min_length: 2, max_length: 50
  end

  def handle(%__MODULE__{name: name}, _ctx),
    do: {:append, %Library.Authors.AuthorRenamed{name: name}}
end
```

`@moduledoc` is the command's documentation: its first line becomes the summary in `/.cratis/commands` and in the generated TypeScript.

### Field types

| Type | Wire | TypeScript |
| --- | --- | --- |
| `:string` | string | `string` |
| `:integer`, `:float` | number | `number` |
| `:boolean` | boolean | `boolean` |
| `:uuid` | string | `Guid` |
| `:date` | `YYYY-MM-DD` | `DateOnly` |
| `:datetime` | ISO 8601 | `Date` |
| `:map` | object | `object` |
| `{:list, type}` | array | `type[]` |
| a `Cratis.Chronicle.Concept` module | the primitive it wraps | that primitive |
| a module that `use Cratis.Arc.Schema` | object | a generated class |

Use a `Cratis.Chronicle.Concept` for domain values such as an author id, so the type is declared once and the same value is what Chronicle records. Nested lists are not supported.

### Field options

| Option | Effect |
| --- | --- |
| `required: true` | Must be present; not nullable |
| `nullable: bool` | May be `nil`; defaults to `true` unless `required` |
| `key: true` | The event source of whatever the command appends |
| `default: value` | The struct default |
| `doc: "text"` | Documentation for the generated proxy |
| `min_length`, `max_length`, `email`, `matches` | String rules |
| `min`, `max`, `greater_than`, `less_than` | Number rules |

Rules are covered in [Validation](validation.md).

### Declarations

- `use Cratis.Arc.Command, id: "register-author"` — an explicit, kebab-case id for the command's route (optional). Without it the route follows the module name; see [Routes come from module names](concepts.md#routes-come-from-module-names).
- `authorize roles: [...]`, `authorize :authenticated`, `authorize policy: :name`, `allow_anonymous()` — see [Authorization and identity](authorization-and-identity.md).
- `response type` — the type returned to the client, for the generated proxy, for example `response :string`.

## The callbacks

Only `handle/2` is required. The order is validate, `provide/2`, then `handle/2`, and each runs only if the previous steps passed.

| Callback | Use it to |
| --- | --- |
| `validate/2` | Add a cross-field or state-dependent rule. Return `:ok` or `{:error, result_or_results}` |
| `provide/2` | Load data once, after authorization and validation. Return `:ok`, `{:ok, map}` (merged into `ctx.provided`) or `{:error, results}` |
| `handle/2` | Decide |

## What handle returns

| Return | Meaning |
| --- | --- |
| `{:append, event}` | Record one event on the command's key |
| `{:append, [event, …]}` | Record several, in order |
| `{:append, events, response}` | Record, and return `response` to the client |
| `{:ok, response}` | Succeed without recording, for example a command that only calls a collaborator |
| `{:error, result_or_results}` | Reject with `Cratis.Arc.Validation.error/3` results |

A command either records what happened or is rejected. Prefer `{:append, …}` for state changes; `{:ok, response}` is for the rare command with nothing to record.

### Routing a command's events

Set routing once on the command. Supply any of the five defaults the command needs:

```elixir
use Cratis.Arc.Command,
  routing: [
    event_source_type: "Accounts",
    event_stream_type: "Trials",
    event_stream_id: "trial-history",
    subject: "trial-contact",
    tags: ["trial"]
  ]
```

Arc applies these defaults to immediate events. The event source id still comes from the command's key or the explicit source on the event.

### Scheduling together with an append

A command that records a fact and the moment it ends makes two changes that belong together. Return both: `Cratis.Arc.Schedule.append/3,4,5`
names an event for Chronicle to append when it is due, beside the events to append now.

```elixir
def handle(%__MODULE__{id: id, days: days}, _ctx) do
  ends = DateTime.add(DateTime.utc_now(), days * 86_400, :second)

  {:append,
   [
     {id, %TrialGranted{days: days}},
     # Same key, so granting again replaces the pending end.
     Cratis.Arc.Schedule.append("trial:#{id}", ends, id, %TrialExpired{ends_at: DateTime.to_iso8601(ends)})
   ]}
end
```

Schedules inherit the command's `routing:` defaults. An explicit value on a schedule wins for that field only. For example,
`Schedule.append(key, ends, event, event_stream_type: "TrialExpirations")` uses the command's key and overrides the stream type;
`Schedule.append(key, ends, id, event, event_stream_type: "TrialExpirations")` also sets the source id explicitly.

Arc sends the events and the schedules in one append and Chronicle commits them in one transaction: either both exist or neither does, so a
refused event never leaves a schedule behind and a crash never leaves a fact that never ends. A refused schedule (an unregistered type,
personal or protected data) refuses the command with a `"schedulesRefused"` validation result; a key that is being delivered at that moment
is `"schedulesDelivering"`, which a client may retry. The scheduled event is frozen when the command runs, so it carries what it needs. The
kernel must advertise `append-with-schedules` (Chronicle 19.245.0 or later); against an older one the command fails with a
`"frameworkFailure"` and nothing is appended. Specs move the in-memory kernel's clock with `Cratis.Chronicle.Testing.advance_time/2`.

To target an event source other than the key, wrap the event: `{:append, {other_id, event}}`. A command whose handler returns an event but declares no `key: true` field and gives no source id is rejected with a `frameworkFailure` result.

Events go to Chronicle with the principal as identity and the request's correlation id. Events for different sources append in separate calls, grouped in order; events for one source append atomically.

### When Chronicle says no

A constraint or concurrency rejection from Chronicle never reaches your code as an exception. Arc reports it as a validation result with reason `constraintViolation` (the constraint name in `reasonDetail`) or `concurrencyViolation`, so a client shows it like any other rejection. The `unique :name` constraint on the sample's `AuthorRegistered` event is how a duplicate name is refused.

## Run a command from code

`Cratis.Arc.execute/3` runs the full pipeline, with the same checks as HTTP.

```elixir
result =
  Cratis.Arc.execute(MyApp.Arc, %RegisterAuthor{id: Cratis.Arc.new_id(), name: "Ada"}, principal: principal)

Cratis.Arc.CommandResult.success?(result)
```

Pass `{RegisterAuthor, %{"id" => "…", "name" => "…"}}` instead of a struct to bind a wire map first. Options include `principal:`, `tenant:`, `correlation_id:`, `metadata:` and `validate_only: true`. The result is a `Cratis.Arc.CommandResult`; `Cratis.Arc.CommandResult.to_wire/1` is the envelope the HTTP host sends. Its shape is the contract with the frontend: see [Result envelopes](results.md).

## Exceptions

An exception in your code becomes a result with `exceptionMessages`. Outside development the message is replaced by a generic one and the stack trace is dropped; the full detail is always logged with the correlation id. Set `expose_exceptions: true` to include them. See [Configuration](configuration.md).

## Next steps

- [Validation](validation.md) for rules, severities and result reasons.
- [Testing](testing.md) to prove a command without a kernel.
