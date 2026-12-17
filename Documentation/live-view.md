---
title: LiveView
description: Call Arc commands and queries from Phoenix LiveView in process, keep assigns current from observable queries, and bind forms to commands with components.
---

LiveView pages and React apps want the same thing from the backend: run a command, read a query, show what went wrong. Arc lets a LiveView do that by calling the pipeline directly. There is no HTTP hop, no JSON, and no generated TypeScript; authorization, validation and recording behave exactly as they do for the HTTP host.

```elixir
use Phoenix.LiveView
use Cratis.Arc.LiveView, application: Library.Arc
```

`use Cratis.Arc.LiveView` imports the helpers below and attaches a hook that applies query updates, so there are no `handle_info` callbacks to write for them.

## Read a query

`assign_query/6` runs a query once and assigns its data. `assign_observable/6` also keeps it current. Both take the socket, an assign key, the read model module, the query name, and optionally arguments.

```elixir
# From: Samples/phoenix/lib/library/web/authors_live.ex
      def mount(_params, session, socket) do
        # The signed-in user lives in the session; Arc reads the principal from the socket on every call.
        socket = if user = session["user"], do: assign(socket, :current_user, user), else: socket

        {:ok,
         socket
         |> assign(:notice, nil)
         |> assign_identity()
         |> assign_observable(:authors, Authors, :live_authors)
         |> new_form()}
      end
```

After `mount`, `@authors` holds the list and `@authors_result` the full `Cratis.Arc.QueryResult`. The assign is always populated, so the connected render never flashes empty; a failed query assigns `[]` (or `nil` for a single-model query).

`assign_observable` subscribes only once the socket is connected, so the static render is a one-shot read. The subscription is a process that ends with the LiveView. The Arc application must be running under your supervision tree.

## Stream a list

`assign_observable/6` replaces the whole list on every change. For a list that is long, or changes often, `stream_observable/6` keeps a [Phoenix stream](https://hexdocs.pm/phoenix_live_view/Phoenix.LiveView.html#stream/4) current instead, so the browser is sent only the items that changed.

```elixir
# Illustrative; `Activity.Queries.observe_activity/2` is any observable query that returns a list
def mount(_params, _session, socket) do
  {:ok, stream_observable(socket, :activity, Activity.Queries, :observe_activity, %{}, key: :sequence_number, insert_at: 0)}
end
```

```heex
<tbody id="activity" phx-update="stream">
  <tr :for={{dom_id, entry} <- @streams.activity} id={dom_id}>...</tr>
</tbody>
```

The first emission fills the stream. After that each change set adds the items that appeared (at `:insert_at`: `-1` appends, the default, and `0` puts them first), updates the items that changed in place, and removes the ones that went; nothing is sent when nothing changed. `@activity_result` holds the `Cratis.Arc.QueryResult` without its data, so a failed or denied query is still told apart from an empty one.

| Option | Default | |
| --- | --- | --- |
| `:key` | the member named `id`, in any case | The identity of an item, by which items are matched. It makes the DOM id `"<stream>-<identity>"` |
| `:dom_id` | | A function from an item to its DOM id, instead of the above |
| `:insert_at` | `-1` | Where an added item goes |

It does not know where the data comes from: a query that watches a MongoDB collection, a Chronicle read model or a `topics:` notification works the same. The whole result is sent again when it cannot be described as changes: the query failed, its items have no identity, or it asks for a sort or a page, because position matters. For a list whose order the query decides and that changes, use `assign_observable/6`. A query that returns one item is refused; a stream needs a list.

The changes are what [delta transfer](queries.md#observable-queries) sends over a hub, from the same `Cratis.Arc.ChangeSet`.

## Run a command

`execute/3` runs the full pipeline as the current caller and returns `{:ok, result}` or `{:error, result}`.

```elixir
# From: Samples/phoenix/lib/library/web/authors_live.ex
  def handle_event("rename", %{"id" => id}, socket) do
    command = %RenameAuthor{id: id, name: "Renamed #{System.unique_integer([:positive])}"}
    {:noreply, assign(socket, :notice, describe(execute(socket, command)))}
  end

  defp describe({:ok, _result}), do: "Renamed."
  defp describe({:error, %{authorized?: false} = result}),
    do: "Not allowed: #{result.authorization_failure_reason}"

  defp describe({:error, _result}), do: "The rename was rejected."
```

## Identity

`assign_identity/2` assigns the `Cratis.Arc.Identity.Result` for the current caller, the same data `GET /.cratis/me` serves, computed by the same `Cratis.Arc.Identity.resolve/2`.

```elixir
# From: Samples/phoenix/lib/library/web/authors_live.ex
          <p id="who">
            {if @identity.authenticated?, do: @identity.details.display_name, else: "Not signed in"}
          </p>
```

An anonymous caller gets a result with `authenticated?: false`. Identity is for presentation; the commands and queries authorize themselves. See [Authorization and identity](authorization-and-identity.md#identity-for-the-frontend).

## Forms

A command is a form. `assign_form/4` assigns a `Phoenix.HTML.Form` for a command; the standard `<.form>` and `<.input>` components work with it, and the pipeline's validation results appear on the field they name.

```elixir
# From: Samples/phoenix/lib/library/web/authors_live.ex
      def handle_event("validate", %{"command" => params}, socket),
        do: {:noreply, validate_form(socket, :form, params)}

      def handle_event("register", %{"command" => params}, socket) do
        case submit_form(socket, :form, params) do
          {:ok, _result, socket} -> {:noreply, socket |> new_form() |> assign(:notice, "Registered.")}
          {:error, socket} -> {:noreply, socket}
        end
      end
```

- `validate_form/3` runs authorization and validation without recording anything, so `phx-change` shows errors as the user types.
- `submit_form/3` executes the command. On success it returns the result and resets the form; on failure it returns the socket with the errors on the form.

Form values arrive as strings. Empty strings become `nil` for fields that are not strings, keys are the `snake_case` field names, and a field the form does not include is simply absent. Include the key as a hidden input, as the sample does. A result with no member, an authorization failure or an exception appears under the form's `:base` errors.

## Who is the caller

Arc reads the principal from the socket's assigns each time it runs something, not once at mount, so a signed-out or demoted user is caught on the next call. It looks at `assigns.arc_principal`, then `assigns.current_scope.user`, then `assigns.current_user`. With `phx.gen.auth` that works as is, provided your authentication hook runs in `on_mount` before the page's `mount`.

To resolve it your own way, give the function that takes the socket and returns a `Cratis.Arc.Principal`:

```elixir
use Cratis.Arc.LiveView, application: MyApp.Arc, principal: {MyAppWeb.Auth, :arc_principal}
```

## Tenant and identity from the request

A LiveView takes its tenant and forwarded identity from the request that opened the socket, the way the HTTP host does, with no code in the page. The application's `tenancy:` resolver and `authentication:` handlers run on the request's headers: `x-cratis-tenant-id` selects the tenant (`arc_tenant`, which becomes the Chronicle namespace of every command and query the page runs), and a trusted `x-ms-client-principal*` identity becomes the caller, ahead of the `principal:` resolver. A forwarded identity exists only when the application trusts forwarded identity headers, the same switch as for HTTP, so a deployment that does not is unchanged.

The endpoint hands the headers to the socket:

```elixir
socket "/live", Phoenix.LiveView.Socket,
  websocket: [connect_info: [:x_headers, :uri, session: @session_options]]
```

Only `x-` headers reach a LiveView, and the tenant is read once when the socket connects. A page that assigns `arc_tenant` itself wins over the resolver. The static render has only the headers of the document request; tools such as Lens send theirs on XHR and WebSocket requests, so the connected render is the one in the selected tenant.

## Test it

`Phoenix.LiveViewTest` works unchanged, with `Cratis.Arc.Test.Case` providing the in-memory kernel:

```elixir
# From: Samples/phoenix/test/library/authors_live_test.exs
      test "the form shows the pipeline's validation errors as you type" do
        {:ok, view, _html} = live(build_conn(), "/live/authors")

        html = view |> form("#register", command: %{name: "A"}) |> render_change()

        assert html =~ "at least 2 characters"
      end
```

See [Testing](testing.md) for the options.

## Limits

`assign_observable/6` assigns whole lists; use `stream_observable/6` when only the changes should be sent. The in-memory kernel used by `Cratis.Arc.Test` has no read-model query surface, so the list stays empty in such tests; see [Testing](testing.md#what-the-in-memory-kernel-cannot-do).

## Next steps

- [Queries](queries.md#observable-queries) for what triggers a re-run.
- [Hosting on Phoenix](hosting/phoenix.md) for the endpoint.
