# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.AuthorizationTest do
  use ExUnit.Case, async: true

  alias Cratis.Arc.{Authorization, Context, Principal}

  for {shape, roles} <- [
        {"nil", nil},
        {"a string", "Reader"},
        {"an enumerable that is not a list", %{role: "Reader"}},
        {"an improper list with a matching role", ["Reader" | :invalid]},
        {"a list with a matching role and a non-binary entry", ["Reader", :invalid]}
      ] do
    test "refuses a role requirement when the caller's roles are #{shape}" do
      principal = Principal.new("u1", "Ada", roles: unquote(Macro.escape(roles)))
      requirement = Authorization.normalize(roles: [ArcRoles.Reader])

      assert {:error, {:forbidden, _}} =
               Authorization.check(requirement, %Context{principal: principal}, :query)
    end
  end

  test "accepts a matching role name for a role module requirement" do
    principal = Principal.new("u1", "Ada", roles: ["Auditor", "Reader"])
    requirement = Authorization.normalize(roles: [ArcRoles.Reader])

    assert :ok = Authorization.check(requirement, %Context{principal: principal}, :query)
  end
end
