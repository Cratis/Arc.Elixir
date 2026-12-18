# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.MongoDB.NamingPolicyTest do
  use ExUnit.Case, async: true

  alias Cratis.Arc.MongoDB.{NamingPolicy, Pluralizer}

  defmodule Library.Book, do: defstruct([:id])
  defmodule Library.Family, do: defstruct([:id])
  defmodule Library.ShipStatus, do: defstruct([:id])
  defmodule Library.APIKey, do: defstruct([:id])

  describe "pluralizing" do
    for {word, plural} <- [
          {"Book", "Books"},
          {"Family", "Families"},
          {"Day", "Days"},
          {"Status", "Statuses"},
          {"ShipStatus", "ShipStatuses"},
          {"Box", "Boxes"},
          {"Church", "Churches"},
          {"Person", "People"},
          {"Child", "Children"},
          {"Index", "Indices"},
          {"Wolf", "Wolves"},
          {"Quiz", "Quizzes"},
          {"Mouse", "Mice"},
          {"Equipment", "Equipment"},
          {"Series", "Series"},
          {"Vessel", "Vessels"},
          {"Package", "Packages"},
          {"Activity", "Activities"}
        ] do
      test "#{word} is #{plural}" do
        assert Pluralizer.pluralize(unquote(word)) == unquote(plural)
      end
    end
  end

  describe "the default policy, as Arc on .NET names things" do
    test "members as defined, collections in the plural" do
      policy = NamingPolicy.resolve(nil)
      assert policy.property_name("display_name") == "display_name"
      assert policy.collection_name(Library.Book) == "Books"
      assert policy.collection_name(Library.Family) == "Families"
    end

    test "camel case names members and collections in camelCase, in the plural" do
      policy = NamingPolicy.resolve(:camel_case)
      assert policy.property_name("display_name") == "displayName"
      assert policy.collection_name(Library.ShipStatus) == "shipStatuses"
    end

    for {pluralize, expected} <- [{true, "APIKeys"}, {false, "APIKey"}] do
      test "camel case preserves a leading acronym with pluralize: #{pluralize}" do
        policy = NamingPolicy.resolve({:camel_case, pluralize: unquote(pluralize)})

        assert policy.collection_name(Library.APIKey) == unquote(expected)
      end
    end

    test "snake case" do
      policy = NamingPolicy.resolve(:snake_case)
      assert policy.collection_name(Library.ShipStatus) == "ship_statuses"
    end
  end

  test "pluralize: false names collections in the singular" do
    assert NamingPolicy.resolve({:camel_case, pluralize: false}).collection_name(Library.Family) ==
             "family"

    assert NamingPolicy.resolve({:none, pluralize: false}).collection_name(Library.Family) ==
             "Family"

    assert NamingPolicy.resolve({:snake_case, pluralize: false}).collection_name(
             Library.ShipStatus
           ) == "ship_status"

    assert NamingPolicy.resolve({:camel_case, pluralize: true}) == NamingPolicy.CamelCase
  end
end
