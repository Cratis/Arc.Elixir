# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.ChangeSetTest do
  use ExUnit.Case, async: true

  alias Cratis.Arc.ChangeSet

  @ada %{id: "1", name: "Ada"}
  @bob %{id: "2", name: "Bob"}

  test "the first emission adds everything" do
    assert %ChangeSet{added: [@ada, @bob], replaced: [], removed: [], identity?: true} =
             ChangeSet.diff(nil, [@ada, @bob])
  end

  test "items are added, replaced and removed by their id" do
    renamed = %{@ada | name: "Ada L."}
    carol = %{id: "3", name: "Carol"}

    assert %ChangeSet{added: [^carol], replaced: [^renamed], removed: [@bob]} =
             ChangeSet.diff([@ada, @bob], [renamed, carol])
  end

  test "an unchanged result is empty" do
    assert ChangeSet.empty?(ChangeSet.diff([@ada], [@ada]))
    refute ChangeSet.empty?(ChangeSet.diff([@ada], []))
  end

  test "the id member matches in any case, with atom or string keys" do
    before = [%{"Id" => "1", "name" => "Ada"}]
    now = [%{"Id" => "1", "name" => "Ada L."}]

    assert %ChangeSet{replaced: [%{"name" => "Ada L."}], added: [], removed: []} =
             ChangeSet.diff(before, now)
  end

  test "structs are matched like maps" do
    before = [%URI{host: "a"}]
    assert %ChangeSet{identity?: false} = ChangeSet.diff(before, [%URI{host: "b"}])
  end

  test "a key names another identity member, snake or camel case" do
    one = %{sequence_number: 1, text: "a"}
    other = %{"sequenceNumber" => 2}

    assert %ChangeSet{identity?: true, added: [^other]} =
             ChangeSet.diff([one], [one, other], key: :sequence_number)
  end

  test "items without an identity list additions and removals, never a replacement" do
    assert %ChangeSet{
             identity?: false,
             added: [%{name: "B"}],
             removed: [%{name: "A"}],
             replaced: []
           } =
             ChangeSet.diff([%{name: "A"}], [%{name: "B"}])
  end

  test "a request for a sort or a page is ordered" do
    assert ChangeSet.ordered?(sort_by: "name")
    assert ChangeSet.ordered?(page_size: 20)
    refute ChangeSet.ordered?(page: nil, page_size: nil, sort_by: "")
    refute ChangeSet.ordered?([])
  end

  test "the wire form names the three lists" do
    assert %{"added" => [@bob], "replaced" => [], "removed" => []} =
             ChangeSet.to_wire(ChangeSet.diff([@ada], [@ada, @bob]))
  end
end
