# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.LiveViewTest do
  # Not async: the Arc application supervisor and endpoint are registered by name.
  use Cratis.Arc.Test.Case,
    application: ArcFixtures.App,
    configure: true,
    event_types: [ArcFixtures.Authors.AuthorRegistered],
    observable: true

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  @endpoint ArcFixtures.Web.Endpoint

  @id "7f4d0f4e-0f4e-4d0f-8f4e-0f4e4d0f8f4e"

  defmodule TenantAuthors do
    use Cratis.Arc.ReadModel, model: ArcFixtures.Authors.Author

    observe :authors, many: true, topics: ["authors"] do
      {:ok, Enum.map(ArcFixtures.Store.all(), &%{&1 | name: "#{ctx.tenant}: #{&1.name}"})}
    end
  end

  defmodule TenantAuthorsLive do
    use Phoenix.LiveView
    use Cratis.Arc.LiveView, application: ArcFixtures.App

    def mount(_params, %{"mode" => mode}, socket) do
      socket = socket |> assign(:mode, mode) |> assign(:arc_tenant, "socket-tenant")
      opts = [tenant: "query-tenant"]

      {:ok,
       case mode do
         :assign -> assign_observable(socket, :authors, TenantAuthors, :authors, %{}, opts)
         :stream -> stream_observable(socket, :authors, TenantAuthors, :authors, %{}, opts)
       end}
    end

    def render(assigns) do
      ~H"""
      <ul :if={@mode == :assign}>
        <li :for={author <- @authors}>{author.name}</li>
      </ul>
      <ul :if={@mode == :stream} id="authors" phx-update="stream">
        <li :for={{id, author} <- @streams.authors} id={id}>{author.name}</li>
      </ul>
      """
    end
  end

  setup do
    ArcFixtures.Store.put([%ArcFixtures.Authors.Author{id: @id, name: "Ada"}])
    :ok
  end

  defp live_as(user), do: live(init_test_session(build_conn(), %{"user" => user}), "/authors")

  test "renders the query's data on the static render and when connected" do
    {:ok, view, html} = live(build_conn(), "/authors")

    assert html =~ "Ada"
    assert render(view) =~ "Ada"
  end

  test "an observable query pushes updates into the view" do
    {:ok, view, _html} = live(build_conn(), "/authors")

    ArcFixtures.Store.put([
      %ArcFixtures.Authors.Author{id: @id, name: "Ada"},
      %ArcFixtures.Authors.Author{id: "b", name: "Bob"}
    ])

    Cratis.Arc.Notifier.notify(ArcFixtures.App, "authors")

    assert eventually(fn -> render(view) =~ "Bob" end)
  end

  for mode <- [:assign, :stream] do
    test "keeps the requested tenant on subsequent #{mode} updates" do
      {:ok, view, html} =
        live_isolated(build_conn(), TenantAuthorsLive, session: %{"mode" => unquote(mode)})

      assert html =~ "query-tenant: Ada"

      for name <- ["Grace", "Katherine"] do
        ArcFixtures.Store.put([%ArcFixtures.Authors.Author{id: @id, name: name}])

        assert eventually(fn ->
                 Cratis.Arc.Notifier.notify(ArcFixtures.App, "authors")
                 render(view) =~ "query-tenant: #{name}"
               end)
      end
    end
  end

  test "validating a form shows the pipeline's errors on the field" do
    {:ok, view, _html} = live(build_conn(), "/authors")

    html = view |> form("#register", command: %{name: ""}) |> render_change()

    assert html =~ "must not be empty"
    assert html =~ ~s(class="error")
  end

  test "a valid form submits through the pipeline and appends the event", %{arc: arc} do
    {:ok, view, _html} = live(build_conn(), "/authors")

    html = view |> form("#register", command: %{name: "Grace"}) |> render_submit()

    assert html =~ "saved"

    Cratis.Arc.Test.assert_appended(arc, ArcFixtures.Authors.AuthorRegistered,
      event_source_id: @id
    )
  end

  test "an invalid form submission shows errors and appends nothing", %{arc: arc} do
    {:ok, view, _html} = live(build_conn(), "/authors")

    html = view |> form("#register", command: %{name: "much too long a name"}) |> render_submit()

    refute html =~ "saved"
    assert html =~ "at most 10 characters"
    Cratis.Arc.Test.refute_appended(arc, ArcFixtures.Authors.AuthorRegistered)
  end

  test "authorization follows the signed-in user on every call" do
    {:ok, anonymous, _} = live(build_conn(), "/authors")
    assert anonymous |> element("#rename") |> render_click() =~ "denied"

    {:ok, admin, _} = live_as(%{id: "u1", name: "root", roles: ["admin"]})
    assert admin |> element("#rename") |> render_click() =~ "previous-"
  end

  test "the caller's identity is assigned from the same source as /.cratis/me" do
    {:ok, anonymous, html} = live(build_conn(), "/authors")
    assert html =~ "nobody"
    refute render(anonymous) =~ "Hello"

    {:ok, signed_in, html} = live_as(%{id: "u1", name: "root", roles: ["admin"]})
    assert html =~ "Hello root"
    assert render(signed_in) =~ "Hello root"
  end

  describe "a stream of an observable query" do
    defp author(id, name), do: %ArcFixtures.Authors.Author{id: id, name: name}

    defp notify_with(authors) do
      ArcFixtures.Store.put(authors)
      Cratis.Arc.Notifier.notify(ArcFixtures.App, "authors")
    end

    test "renders what the query returns on the static render and when connected" do
      {:ok, view, html} = live(build_conn(), "/authors/stream")

      assert html =~ "Ada"
      assert render(view) =~ "Ada"
    end

    test "adds an item that appeared" do
      {:ok, view, _html} = live(build_conn(), "/authors/stream")

      notify_with([author(@id, "Ada"), author("b", "Bob")])

      assert eventually(fn -> render(view) =~ "Bob" end)
      assert render(view) =~ "Ada"
    end

    test "updates an item that changed, in place" do
      {:ok, view, _html} = live(build_conn(), "/authors/stream")

      notify_with([author(@id, "Ada Lovelace")])

      assert eventually(fn -> render(view) =~ "Ada Lovelace" end)
      refute render(view) =~ ~r/<li[^>]*>Ada<\/li>/
    end

    test "removes an item that went" do
      {:ok, view, _html} = live(build_conn(), "/authors/stream")

      notify_with([author("b", "Bob")])

      assert eventually(fn -> render(view) =~ "Bob" and not (render(view) =~ "Ada") end)
    end

    test "sends the browser nothing when the result did not change" do
      {:ok, view, _html} = live(build_conn(), "/authors/stream")
      before = render(view)

      notify_with([author(@id, "Ada")])
      Process.sleep(120)

      assert render(view) == before
    end
  end

  describe "the request's tenant and forwarded identity" do
    @principal %{userId: "alice", userDetails: "Alice", userRoles: ["admin"], claims: []}
               |> Jason.encode!()
               |> Base.encode64()

    defp configure_arc(options) do
      previous = Application.get_env(:cratis_arc, ArcFixtures.App)
      Application.put_env(:cratis_arc, ArcFixtures.App, Keyword.merge(previous, options))
      Cratis.Arc.Application.refresh(ArcFixtures.App)

      on_exit(fn ->
        Application.put_env(:cratis_arc, ArcFixtures.App, previous)
        Cratis.Arc.Application.refresh(ArcFixtures.App)
      end)
    end

    defp with_tenant(conn, tenant),
      do: Plug.Conn.put_req_header(conn, "x-cratis-tenant-id", tenant)

    defp forwarded(conn) do
      conn
      |> Plug.Conn.put_req_header("x-ms-client-principal", @principal)
      |> Plug.Conn.put_req_header("x-ms-client-principal-id", "alice")
      |> Plug.Conn.put_req_header("x-ms-client-principal-name", "Alice")
    end

    test "a page runs in the tenant the x-cratis-tenant-id header selects" do
      {:ok, view, html} = live(with_tenant(build_conn(), "acme"), "/authors")

      assert html =~ ~s(id="tenant">&quot;acme&quot;)
      assert render(view) =~ "&quot;acme&quot;"
    end

    test "a page without the header is in the default tenant" do
      {:ok, _view, html} = live(build_conn(), "/authors")

      assert html =~ ~s(id="tenant">nil)
    end

    test "a page that sets arc_tenant itself is not overridden by the resolver" do
      socket = %Phoenix.LiveView.Socket{
        assigns: %{__changed__: %{}, arc_tenant: "fixed"},
        private: %{lifecycle: %Phoenix.LiveView.Lifecycle{}, live_temp: %{}}
      }

      {:cont, socket} =
        Cratis.Arc.LiveView.on_mount({:default, ArcFixtures.App, nil}, %{}, %{}, socket)

      assert socket.assigns.arc_tenant == "fixed"
    end

    test "a forwarded identity is the caller when the application trusts it" do
      configure_arc(
        authentication: [Cratis.Arc.Authentication.MicrosoftIdentityPlatform],
        trust_forwarded_identity_headers: true
      )

      {:ok, view, html} = live(forwarded(build_conn()), "/authors")

      assert html =~ ~s(id="caller">alice)
      assert view |> element("#rename") |> render_click() =~ "previous-"
    end

    test "a roles provider adds its roles to the forwarded identity when the socket mounts" do
      configure_arc(
        authentication: [Cratis.Arc.Authentication.MicrosoftIdentityPlatform],
        trust_forwarded_identity_headers: true,
        roles_providers: [ArcFixtures.Roles.GrantsEditor]
      )

      {:ok, view, _html} = live(forwarded(build_conn()), "/authors")

      assert %Cratis.Arc.Principal{id: "alice", roles: ["admin", "editor"]} =
               :sys.get_state(view.pid).socket.assigns.arc_forwarded_principal
    end

    test "a roles provider that cannot answer leaves the socket without a forwarded identity" do
      configure_arc(
        authentication: [Cratis.Arc.Authentication.MicrosoftIdentityPlatform],
        trust_forwarded_identity_headers: true,
        roles_providers: [ArcFixtures.Roles.Unavailable]
      )

      {:ok, view, _html} = live(forwarded(build_conn()), "/authors")

      assert :sys.get_state(view.pid).socket.assigns.arc_forwarded_principal == nil
    end

    test "a forwarded identity is ignored when the application does not trust it" do
      configure_arc(authentication: [Cratis.Arc.Authentication.MicrosoftIdentityPlatform])

      {:ok, view, _html} = live(forwarded(build_conn()), "/authors")

      assert view |> element("#rename") |> render_click() =~ "denied"
    end
  end

  defp eventually(fun, attempts \\ 40) do
    cond do
      fun.() -> true
      attempts == 0 -> false
      true -> Process.sleep(25) && eventually(fun, attempts - 1)
    end
  end
end
