# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.MongoDB.CollationTest do
  use MongoFixtures.Case

  alias Cratis.Arc.MongoDB
  alias MongoFixtures.Books.Book

  defp add(ctx, titles) do
    for title <- titles,
        do: {:ok, _} = MongoDB.insert({ctx, Book}, %Book{id: Cratis.Arc.new_id(), title: title})
  end

  defp titles(books), do: Enum.map(books, & &1.title)

  defp create_case_insensitive_collection(ctx) do
    collection = MongoDB.collection(ctx, Book)

    :ok =
      Mongo.create(collection.topology, collection.name,
        database: collection.database,
        collation: %{locale: "en", strength: 2}
      )
  end

  test "a sort ignores case by default", %{ctx: ctx} do
    add(ctx, ["banana", "Apple", "cherry", "Banana2"])

    assert titles(MongoDB.all({ctx, Book}, sort: [title: :asc])) == [
             "Apple",
             "banana",
             "Banana2",
             "cherry"
           ]
  end

  test "a filter ignores case by default", %{ctx: ctx} do
    add(ctx, ["Dune"])

    assert [%Book{title: "Dune"}] = MongoDB.find({ctx, Book}, %{title: "dune"})
    assert MongoDB.count({ctx, Book}, %{title: "DUNE"}) == 1
  end

  test "a call can use binary comparison on a case-insensitive collection", %{ctx: ctx} do
    create_case_insensitive_collection(ctx)
    add(ctx, ["banana", "Apple", "Cherry"])

    assert titles(MongoDB.all({ctx, Book}, sort: [title: :asc], collation: nil)) == [
             "Apple",
             "Cherry",
             "banana"
           ]

    assert MongoDB.find({ctx, Book}, %{title: "apple"}, collation: nil) == []
  end

  test "a call can ask for another collation", %{ctx: ctx} do
    add(ctx, ["item 10", "item 9"])

    assert titles(
             MongoDB.all({ctx, Book},
               sort: [title: :asc],
               collation: %{locale: "en", numericOrdering: true}
             )
           ) ==
             ["item 9", "item 10"]
  end

  test "a page sorts the same way", %{ctx: ctx} do
    add(ctx, ["b", "A", "c", "D"])

    assert titles(
             MongoDB.page({ctx, Book}, %{}, sort: [title: :asc], page: 0, page_size: 3).items
           ) == ["A", "b", "c"]
  end

  test "an index has the collation, so a unique one ignores case", %{ctx: ctx} do
    :ok = MongoDB.create_index({ctx, Book}, [title: :asc], unique: true)
    add(ctx, ["Dune"])

    assert {:error, :duplicate} =
             MongoDB.insert({ctx, Book}, %Book{id: Cratis.Arc.new_id(), title: "dune"})
  end

  test "a binary unique index allows case variants on a case-insensitive collection", %{ctx: ctx} do
    create_case_insensitive_collection(ctx)
    :ok = MongoDB.create_index({ctx, Book}, [title: :asc], unique: true, collation: nil)
    add(ctx, ["Dune"])

    assert {:ok, %Book{}} =
             MongoDB.insert({ctx, Book}, %Book{id: Cratis.Arc.new_id(), title: "dune"})
  end

  @tag mongo_options: [collation: nil]
  test "the application can default to binary comparison on a case-insensitive collection", %{
    ctx: ctx
  } do
    create_case_insensitive_collection(ctx)
    add(ctx, ["Apple"])

    assert %Cratis.Arc.Page{items: [], total: 0} = MongoDB.page({ctx, Book}, %{title: "apple"})
  end

  @tag mongo_options: [collation: [locale: "nb", strength: 1]]
  test "the collation of the options is MongoDB's own document", %{ctx: ctx} do
    add(ctx, ["Étoile"])

    assert [%Book{}] = MongoDB.find({ctx, Book}, %{title: "etoile"})
  end

  test "a lookup by id does not use it", %{ctx: ctx} do
    [{:ok, book}] = add(ctx, ["Dune"])

    assert %Book{title: "Dune"} = MongoDB.find_by_id({ctx, Book}, book.id)
  end
end
