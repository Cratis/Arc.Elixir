# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.NewIdTest do
  use ExUnit.Case, async: true

  @uuid ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-([47])[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/

  test "a v4 id is the default" do
    assert [_, "4"] = Regex.run(@uuid, Cratis.Arc.new_id())
  end

  test "a v7 id is a UUID of version 7" do
    assert [_, "7"] = Regex.run(@uuid, Cratis.Arc.new_id(:v7))
  end

  test "v7 ids made later sort after those made earlier" do
    ids =
      for _ <- 1..5 do
        Process.sleep(2)
        Cratis.Arc.new_id(:v7)
      end

    assert ids == Enum.sort(ids)
    assert length(Enum.uniq(ids)) == 5
  end

  test "a v7 id carries the time it was made" do
    before = System.os_time(:millisecond)

    <<ms::48, _::binary>> =
      Cratis.Arc.new_id(:v7) |> String.replace("-", "") |> Base.decode16!(case: :lower)

    assert ms in before..System.os_time(:millisecond)
  end
end
