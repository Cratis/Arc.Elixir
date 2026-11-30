# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.ReadModelTest do
  use ExUnit.Case, async: true

  defmodule Book do
    use Cratis.Chronicle.ReadModels.ReadModel

    schema do
      field :id, :uuid
      field :title, :string
      field :published_at, :datetime
    end
  end

  defmodule Books do
    use Cratis.Arc.ReadModel, model: Cratis.Arc.ReadModelTest.Book

    @doc "One book."
    query :book, params: [id: :uuid, edition: {:integer, optional: true}], many: false do
      {:ok, %{id: id, edition: edition, args: args, tenant: ctx.tenant}}
    end

    observe :live_books, topics: ["books"] do
      {:ok, []}
    end
  end

  test "binds the declared parameters, the arguments and the context in the block" do
    assert {:ok, %{id: "b1", edition: nil, args: %{id: "b1"}, tenant: "t1"}} =
             Books.book(%{id: "b1"}, %{tenant: "t1"})
  end

  test "describes each block as a query of the read model" do
    assert [book, live] = Books.__arc__().queries

    assert %{name: :book, many?: false, observable?: false, doc: "One book."} = book

    assert Enum.map(book.params, &{&1.name, &1.type, &1.required?}) ==
             [{:id, :uuid, true}, {:edition, :integer, false}]

    assert %{name: :live_books, observable?: true, topics: ["books"]} = live
  end

  test "reads the model's field types from its Chronicle schema" do
    assert Enum.map(Cratis.Arc.Schema.model_fields(Book), &{&1.name, &1.type}) ==
             [id: :uuid, title: :string, published_at: :datetime]
  end

  test "refuses @query, which 2.0 removed" do
    assert_raise CompileError, ~r/@query was removed in Arc 2.0/, fn ->
      defmodule StillAnnotated do
        use Cratis.Arc.ReadModel, model: Cratis.Arc.ReadModelTest.Book

        @query many: true
        def all(_args, _ctx), do: {:ok, []}
      end
    end
  end

  test "refuses the removed types: option" do
    assert_raise CompileError, ~r/types: option was removed in Arc 2.0/, fn ->
      defmodule WithTypes do
        use Cratis.Arc.ReadModel, model: Cratis.Arc.ReadModelTest.Book, types: [id: :uuid]
      end
    end
  end
end
