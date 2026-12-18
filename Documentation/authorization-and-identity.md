---
title: Authorization and identity
description: Require roles, policies or authentication on commands and queries, plug in your own authentication, and serve the caller's identity to the frontend.
---

Arc decides what a caller may do. It does not decide who the caller is: that stays with the authentication you already have. Arc reads the result.

## Require something

Declare the requirement on the artifact. With no declaration it is open.

```elixir
authorize roles: ["editor"]      # at least one of these roles
authorize :authenticated         # any signed-in caller
authorize policy: :can_publish   # a named policy
allow_anonymous()                # explicitly open
```

On a read model, `authorize` applies to every query in the module. A single query overrides it with an option: `query :all_authors, authorize: [roles: ["admin"]] do ... end` or `query :all_authors, allow_anonymous: true do ... end`.

A caller who is not signed in and hits a requirement gets `isAuthorized: false` with status 403 and the reason in `authorizationFailureReason`. Authorization runs before binding and validation, so a denied caller learns nothing about the request's validity.

## Declare roles as modules

A role can be a module. Write `use Cratis.Arc.Role` in it: the last segment of the module name is the name of the role, and the summary of its `@moduledoc` is the description. This is the same idea as naming audiences for availability, and it keeps the role, what it carries and where it is required together, so a misspelled role is a compile error and not a role nobody holds.

```elixir
defmodule MyApp.Roles.Reader do
  @moduledoc "Reads the workspace."
  use Cratis.Arc.Role
end

defmodule MyApp.Roles.Maintainer do
  @moduledoc "Runs the workspace."
  use Cratis.Arc.Role,
    name: "workspace-maintainer",
    carries: [MyApp.Roles.Reader, "cratis-identity:access-administrator"],
    operator_only: true
end

# In a command or a read model:
authorize roles: [MyApp.Roles.Maintainer, MyApp.Roles.Reader]
```

`name:` pins the name when it must differ from the module, which is what to do when the role already exists as a claim. `carries:` lists the roles a holder also holds, as modules or as names for roles that are not modules of this application, such as the roles of Cratis Identity. `operator_only: true` says that only the operator may assign the role. `authorize roles:` takes role modules and names alike, so existing declarations keep working.

A role for the organization that owns the solution, such as its support staff, is a system owner role: `use Cratis.Arc.SystemOwnerRole` instead of `use Cratis.Arc.Role`, or `system_owner: true` in the `roles:` option. It is surfaced and assignable only in the system owner tenant, and a holder there holds it in every tenant they enter. It is not `operator_only`, which says who may assign a role rather than where.

Arc finds role modules where it finds commands and read models. A role without a module is declared with the application's `roles:` option: `roles: [[name: "Support", description: "Helps customers", carries: [MyApp.Roles.Reader]]]`. Declaring a role grants it to nobody and changes no check.

`GET /.cratis/authorization` answers the declared roles, ordered by name, with their `description`, `carries`, `operatorOnly` and `systemOwner`, and the `roles`, `policies` and `allowsAnonymous` of every command and query, in the shape of Arc on .NET. A role that an operation names without a declaration is in it with an empty description. A role declared twice with different content, one that carries itself and one with a blank name raise.

## Scope a query to the caller

To return only what belongs to the caller, declare the caller as a query parameter instead of reading an argument:

```elixir
query :my_orders, params: [user_id: {:caller_identity, :id}] do
  {:ok, Orders.for_user(user_id)}
end
```

Arc fills `user_id` from the `sub` claim of the principal that authorization used (the represented user in an on-behalf session, never the actor). `{:caller_identity, :user_name}` reads `preferred_username` and falls back to the principal's name. A request cannot set it: a value sent under that name is ignored. A caller that is anonymous, not authenticated, or has no such claim is refused with `403` and the query does not run, on every transport. See [Queries](queries.md#scope-a-query-to-the-caller).

## Policies

A policy is a module that decides from the full context. Register it by name on the application.

```elixir
defmodule MyApp.Policies.CanPublish do
  @behaviour Cratis.Arc.Policy

  @impl true
  def authorize?(ctx, _subject), do: ctx.principal.claims["publisher"] == true
end
```

```elixir
config :my_app, MyApp.Arc, policies: [can_publish: MyApp.Policies.CanPublish]
```

`subject` is the command struct for a command and `:query` for a query.

## Tell Arc who is calling

A `Cratis.Arc.Principal` holds `id`, `name`, `authenticated?`, `roles` and `claims`. Arc builds one from your authentication through a chain of handlers, in the order of the `authentication:` option. The first handler that recognizes the request decides:

| A handler returns | Result |
| --- | --- |
| `{:authenticated, principal}` | The chain stops with that principal |
| `:failed` | Terminal: later handlers do not run and the caller gets a generic 401 |
| `:anonymous` | Not recognized; the next handler tries. Anonymous is final only when none recognized the request |

The default handler, `Cratis.Arc.Authentication.FromAssigns`, reads what your own plug assigned:

- `conn.assigns.arc_principal`, a `Cratis.Arc.Principal`;
- `conn.assigns.current_scope.user`, the `phx.gen.auth` shape;
- `conn.assigns.current_user`, a map with `:id` and optionally `:name`, `:email`, `:roles`.

So with `phx.gen.auth`, put `Cratis.Arc.Plug` after the plug that fetches the current user and nothing else is needed. For tokens or a gateway, write a plug that assigns `arc_principal`, or implement `Cratis.Arc.Authentication`:

```elixir
defmodule MyApp.TokenAuthentication do
  @behaviour Cratis.Arc.Authentication

  @impl true
  def authenticate(conn) do
    case Plug.Conn.get_req_header(conn, "authorization") do
      ["Bearer " <> token] ->
        case MyApp.Tokens.verify(token) do
          {:ok, user} -> {:authenticated, Cratis.Arc.Principal.new(user.id, user.name, roles: user.roles)}
          :error -> :failed
        end

      _ ->
        :anonymous
    end
  end
end
```

The Phoenix sample's `Library.Web.DevAuth` is a demo sign-in built the same way; it is for demonstration, not production.

### Add what the application knows

Handlers do not combine: the first one that recognizes the request decides who the caller is, and the others never run. What your application knows about that caller (the roles it grants, a tenant, a claim derived from another) is added afterwards, whichever handler authenticated them. There are two ways, and both run once per request after authentication, never for an anonymous caller.

A **roles provider** returns roles from your own source. Arc adds them to the roles the principal already has, without duplicates, so nothing the credential said is removed.

```elixir
defmodule MyApp.Roles do
  @behaviour Cratis.Arc.RolesProvider

  @impl true
  def roles(principal, _conn), do: {:ok, MyApp.Access.roles_of(principal.id)}
end
```

A **claims transformation** returns the whole principal, for anything that is more than roles. It is the counterpart of ASP.NET Core's `IClaimsTransformation`.

```elixir
defmodule MyApp.Claims do
  @behaviour Cratis.Arc.ClaimsTransformation

  @impl true
  def transform(principal, _conn),
    do: {:ok, %{principal | claims: Map.put(principal.claims, "department", MyApp.Directory.department(principal.id))}}
end
```

```elixir
config :my_app, MyApp.Arc,
  claims_transformations: [MyApp.Claims],
  roles_providers: [MyApp.Roles]
```

| Option | Runs | Each receives |
| --- | --- | --- |
| `claims_transformations:` | first, in order | the principal the handler built, then what the one before returned |
| `roles_providers:` | after the transformations, in order | the principal with the roles the providers before added |

Both return `{:ok, ...}`, or `{:error, reason}` when they cannot answer. Arc then refuses the request as not authenticated (401) and logs the reason, rather than continuing with fewer roles than the caller has. Raising is a 500, as anywhere in your code.

Arc runs them once per request and caches nothing. Read from a source that is cheap to ask, such as a read model or an in-memory projection, and let that source decide how fresh its answer is.

In a LiveView they run once, when the socket mounts, on the request that opened it, so the roles are those of that moment. A principal your own `principal:` resolver returns is yours and is not transformed. The identity endpoint, `authorize roles:` and policies all read the transformed principal.

## Identity for the frontend

Authentication establishes who is calling. Identity is what the UI shows about them: name, roles and application-specific details. The React packages read it from `GET /.cratis/me`, and LiveView reads the same data in process.

Identity is presentation data and never an authorization decision. It adds no trusted claims and protects no command or query; those authorize themselves.

### Provide the details

Implement `Cratis.Arc.Identity.Provider`. Arc finds it in your application, so there is nothing to register.

```elixir
# From: Samples/phoenix/lib/library/identity/provider.ex
      use Cratis.Arc.Identity.Provider, details: Library.Identity.IdentityDetails

      @impl true
      def details(%Cratis.Arc.Identity.Context{name: name, principal: principal}) do
        {:ok,
         %Library.Identity.IdentityDetails{
           display_name: "Hello, #{name}",
           can_rename: "editor" in principal.roles
         }}
      end
```

`details:` names the type of the details, a `Cratis.Arc.Schema` module:

```elixir
# From: Samples/phoenix/lib/library/identity/identity_details.ex
      use Cratis.Arc.Schema

      schema do
        field :display_name, :string, required: true
        field :can_rename, :boolean, required: true
      end
```

It does three jobs. `/.cratis/identity-details/schema` serves its JSON schema. [Proxy generation](react-proxies.md) turns it into a TypeScript class, so `useIdentity` is typed. And the wire uses its `camelCase` field names.

The callback receives a `Cratis.Arc.Identity.Context` built from the request principal on every call, so cache expensive lookups inside it:

| Field | Meaning |
| --- | --- |
| `id` | The identity identifier; `"unknown"` when the principal has none |
| `name` | The display name |
| `claims` | `{type, value}` string pairs from the principal, plus a `{"role", role}` pair per role |
| `principal` | The full `Cratis.Arc.Principal` |

It returns `{:ok, details}`, or `{:unauthorized, details}` when the user is signed in but may not use the application at all. A `Cratis.Arc.Identity.Details` struct says the same with a flag. An application without a provider does not serve `/.cratis/me`, and the client treats that as "no identity endpoint". Give the application more than one provider and startup fails, naming them; pick one with the `identity_details:` option.

Return `%Cratis.Arc.Identity.Details{details: details, roles: ["Reviewer"]}` to add display-only roles. Successful identities from `/.cratis/me` and LiveView's `assign_identity/2` combine these with the principal's roles, remove blanks and duplicates, and sort in case-sensitive ordinal order without trimming nonblank roles. The principal is unchanged: roles from identity details do not grant access to commands, queries, or policies.

### What the endpoint answers

| Caller | Status | Body |
| --- | --- | --- |
| Not signed in | 401 | empty |
| Signed in, provider says `:unauthorized` | 403 | empty |
| Signed in and allowed | 200 | `{id, name, isAuthenticated, isAuthorized, roles, details, rehearsal, switching}` |

`rehearsal` is the [rehearsal](rehearsals.md) the request runs in (`null` for production) and `switching` what the caller can switch, see [What `/.cratis/me` reports](rehearsals.md#what-cratisme-reports).

Every response is private: `Cache-Control: no-store, private` and `Vary: Cookie`, because it holds per-user data. Do not let a shared cache override that. Arc does not read or write an identity cookie.

### In LiveView

`assign_identity/2` assigns the same `Cratis.Arc.Identity.Result` the endpoint would serve. See [LiveView](live-view.md#identity).

### Authorize a whole namespace

A `Cratis.Arc.Filter` is a cross-cutting rule that runs for every command and query, after authorization and before validation. It sees the context and the descriptor of the artifact, and answers `:ok` or `{:unauthorized, reason}`. Register the filters on the application with `filters: [...]`. This one requires a role of every artifact in one namespace, without the artifacts saying anything about it:

```elixir
# From: Samples/showcase/lib/samples/cross_cutting_authorization/filter.ex
  @behaviour Cratis.Arc.Filter

  @protected ["Samples", "CrossCuttingAuthorization"]
  @required_role "CrossCuttingAuthorization"

  @impl true
  def on_command(ctx, %Cratis.Arc.Descriptor{namespace: @protected}), do: check(ctx)
  def on_command(_ctx, _descriptor), do: :ok

  @impl true
  def on_query(ctx, %Cratis.Arc.Descriptor{namespace: @protected}, _query), do: check(ctx)
  def on_query(_ctx, _descriptor, _query), do: :ok
```

`ctx.query` holds the paging and sorting of a query, for a filter that cares. An unauthorized result is a `403` and the artifact never runs.

### Development users and tenants

Tools such as Lens read `/.cratis/users` and `/.cratis/tenants` to offer users and tenants to sign in as. Implement `Cratis.Arc.Identity.UsersProvider` and `Cratis.Arc.Identity.TenantsProvider` in development-only modules; Arc discovers them and concatenates what they return.

```elixir
# From: Samples/phoenix/lib/library/identity/dev_users.ex
      @behaviour Cratis.Arc.Identity.UsersProvider

      @impl true
      def users do
        [
          %Cratis.Arc.Identity.User{user_id: "ada", user_details: "ada", roles: []},
          %Cratis.Arc.Identity.User{user_id: "ed", user_details: "ed", roles: ["editor"]}
        ]
      end
```

A user is listed on the wire as a `microsoftIdentity` client principal (`identityProvider`, `userId`, `userDetails`, `userRoles`, `claims`) plus `details`; a tenant as `{id, name}`. A list is not proof of authentication or membership, and it is not how a request's tenant is chosen. Keep these modules out of production builds.

## Signing in through an ingress or Lens

`Cratis.Arc.Authentication.MicrosoftIdentityPlatform` authenticates from the Microsoft identity platform headers an ingress supplies, and from the same headers Lens injects in development. It matches Arc on .NET:

| Header | Content |
| --- | --- |
| `x-ms-client-principal` | The base64 client principal: `identityProvider`, `userId`, `userDetails`, `userRoles`, `claims` |
| `x-ms-client-principal-id` | The identifier; the RFC 8187 `UTF-8''…` form is percent-decoded |
| `x-ms-client-principal-name` | The name, used when `userDetails` is empty |

All three headers are required on the unsigned path. The id comes from `x-ms-client-principal-id`, the name from `userDetails`, and the roles from `userRoles` and from claims of the type `http://schemas.microsoft.com/ws/2008/06/identity/claims/role`. The identity provider is kept as the claim `urn:cratis:arc:identity:provider`. A payload that is not valid base64 JSON fails the request with 401.

```elixir
config :my_app, MyApp.Arc,
  authentication: [Cratis.Arc.Authentication.MicrosoftIdentityPlatform, Cratis.Arc.Authentication.FromAssigns],
  trust_forwarded_identity_headers: true
```

:::caution[Unsigned headers are not proof]
Base64 is not a signature. The handler ignores the headers, and the request stays anonymous, until you set `trust_forwarded_identity_headers: true`. Set it only when every request reaches the application through an ingress that authenticates callers, strips caller-supplied identity headers and writes trusted replacements, and when nothing can reach the application directly. The setting applies to every route, including the discovery routes. The first time an untrusted request carries the headers, Arc logs a warning naming the setting. Prefer the signed envelope below.
:::

## Signed forwarded identity

The signed envelope lets the application verify that the identity headers came from your ingress, so it does not have to trust the network. Arc verifies it exactly as Arc on .NET does: an HMAC-SHA256 over a canonical form of the request, carried in `x-cratis-forwarded-identity-signature` as `v1.<keyId>.<timestamp>.<nonce>.<mac>`.

```elixir
config :my_app, MyApp.Arc,
  authentication: [Cratis.Arc.Authentication.MicrosoftIdentityPlatform],
  trust_forwarded_identity_headers: true,
  forwarded_identity: [
    enabled: true,
    audience: "my-app",
    keys: [[key_id: "k1", secret_base64: System.fetch_env!("ARC_FORWARDED_IDENTITY_KEY")]]
  ]
```

Each secret is exactly 32 random bytes, standard-base64 encoded. Configure one to eight keys, so a key can be rotated while the old one still verifies. With the envelope enabled, a request with identity headers but no valid signature is rejected with 401; the headers alone are never enough.

The MAC covers the audience, key id, timestamp, nonce, method, canonical path and query, the tenant header, and the identity headers, so none can be changed in flight. A signature is accepted for 60 seconds in the past and 30 seconds ahead, and a nonce can be used once per audience and key.

### Version 3: rehearsals

An envelope starting with `v3` (`v3.<keyId>.<timestamp>.<nonce>.<mac>`, canonical input prefixed `Cratis.AuthProxy.ForwardedIdentity.v3`) also covers `x-cratis-rehearsal`, `x-cratis-availability-overrides` and `x-cratis-availability-override-permission`, each with exactly one value. AuthProxy writes them after confirming a [rehearsal](rehearsals.md) selection with the application. With signed forwarded identity enabled, Arc trusts a rehearsal and availability overrides only under a verified v3 proof: a rehearsal header without one is refused with 403, and overrides without one are dropped. A v1 envelope still authenticates the caller and proves nothing about them.

:::note[Replay memory is per node]
Seen nonces are kept in memory by a process that `Cratis.Arc.Application` starts, up to 100,000 entries. A replay is refused only on the node that saw the original, so give each node its own key or route a caller to one node if that matters. If the application is not started, verification fails closed.
:::

## Acting on behalf of a user

An ingress can let a support person or a service act as a user. It adds a signed assertion that names the actor, and Arc then answers with the user as the principal and the actor beside it, as Arc on .NET does.

```elixir
config :my_app, MyApp.Arc,
  trust_forwarded_identity_headers: true,
  on_behalf_of: [
    enabled: true,
    issuer: "https://auth.example.com",
    audience: "my-app",
    service: "my-app",
    clock_skew: 30,
    signing_keys: [[key_id: "authproxy-2026", public_key_pem: File.read!("authproxy.pub.pem")]]
  ]
```

The assertion is an RS256 JWS. Arc checks the signature against RSA public keys of at least 2048 bits (a private key is refused), then the issuer, audience, optional service, the key id, a lifetime of at most five minutes, a unique `jti`, the HTTP method and path, the tenant, and hashes that bind the assertion to the user and actor headers. Any failure is a 401 with a fixed message and never reveals which check failed.

On success `Cratis.Arc.Principal.actor/1` returns the acting principal and `Cratis.Arc.Principal.acted_on_behalf_of?/1` is true. Chronicle records the actor as the cause of an append, on behalf of the user. Without the `on_behalf_of` option, a request that carries an assertion is rejected rather than ignored.

## Discovery routes

`/.cratis/commands`, `/.cratis/queries`, `/.cratis/authorization`, `/.cratis/identity-details/schema`, `/.cratis/users` and `/.cratis/tenants` list your operations, schemas and development fixtures to anyone who can reach them. `/.cratis/structure`, `/.cratis/availability/model` and `/.cratis/rehearsals` describe the application to tooling the same way. By default they require an authenticated caller (401 otherwise). Set `introspection: :anonymous` for development, or `introspection: false` to remove them. `/.cratis/me` is not affected. See [Configuration](configuration.md).

## Next steps

- [Hosting on Phoenix](hosting/phoenix.md#csrf-and-cookie-sessions) covers cookie sessions and CSRF.
- [React and generated proxies](react-proxies.md) generates the typed identity details class.
