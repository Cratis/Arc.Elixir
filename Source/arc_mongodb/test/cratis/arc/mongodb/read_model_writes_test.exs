# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.MongoDB.ReadModelWritesTest do
  use ExUnit.Case, async: true

  alias Cratis.Arc.MongoDB.ReadModelWrites

  @models """
  defmodule Shop.OrderProjection do
    use Cratis.Chronicle.Projections.Projection, model: Shop.Order
  end

  defmodule Shop.CustomerReducer do
    use Cratis.Chronicle.Reducers.Reducer, model: Shop.Customer
  end
  """

  @moduletag :tmp_dir

  defp findings(dir, body, extra \\ []) do
    File.write!(Path.join(dir, "models.ex"), @models)
    File.write!(Path.join(dir, "app.ex"), body)
    Enum.each(extra, fn {name, text} -> File.write!(Path.join(dir, name), text) end)

    dir |> List.wrap() |> ReadModelWrites.check() |> Enum.map(&{&1.function, &1.model})
  end

  test "reports a write to a model a projection builds", %{tmp_dir: dir} do
    body = """
    defmodule Shop.Commands do
      alias Cratis.Arc.MongoDB

      def place(ctx, order), do: MongoDB.insert({ctx, Shop.Order}, order)
    end
    """

    assert findings(dir, body) == [insert: "Order"]
  end

  test "reports a write to a model a reducer builds", %{tmp_dir: dir} do
    body = """
    defmodule Shop.Commands do
      def remove(ctx, id), do: Cratis.Arc.MongoDB.delete({ctx, Shop.Customer}, id)
    end
    """

    assert findings(dir, body) == [delete: "Customer"]
  end

  test "reports every write", %{tmp_dir: dir} do
    calls =
      ~w(insert insert_many save update update_many delete delete_many)
      |> Enum.map_join(
        "\n",
        &"  def #{&1}(ctx), do: Cratis.Arc.MongoDB.#{&1}({ctx, Shop.Order}, 1)"
      )

    assert dir |> findings("defmodule Shop.All do\n#{calls}\nend\n") |> length() == 7
  end

  test "follows a scope bound to a variable", %{tmp_dir: dir} do
    body = """
    defmodule Shop.Commands do
      alias Cratis.Arc.MongoDB

      def clear(ctx) do
        orders = MongoDB.collection(ctx, Shop.Order)
        MongoDB.delete_many(orders)
      end
    end
    """

    assert findings(dir, body) == [delete_many: "Order"]
  end

  test "reports only the write made while the variable holds a backed scope", %{tmp_dir: dir} do
    body = """
    defmodule Shop.Commands do
      alias Cratis.Arc.MongoDB

      def clear(ctx) do
        scope = MongoDB.collection(ctx, Shop.Order)
        MongoDB.delete_many(scope)
        scope = MongoDB.collection(ctx, Shop.Note)
        MongoDB.delete(scope, "old")
      end
    end
    """

    assert findings(dir, body) == [delete_many: "Order"]
  end

  for {kind, block} <- [
        {"if", "if active?, do: (BODY)"},
        {"unless", "unless active?, do: (BODY)"},
        {"Kernel.if", "Kernel.if active?, do: (BODY)"},
        {"Kernel.unless", "Kernel.unless active?, do: (BODY)"},
        {"Elixir.Kernel.if", "Elixir.Kernel.if active?, do: (BODY)"},
        {"case", "case active? do true -> (BODY); false -> :ok end"},
        {"cond", "cond do active? -> (BODY); true -> :ok end"},
        {"with", "with true <- active? do BODY end"},
        {"fn", "fn -> BODY end"},
        {"try", "try do BODY after :ok end"}
      ] do
    test "keeps the outer scope after rebinding in #{kind}", %{tmp_dir: dir} do
      block = String.replace(unquote(block), "BODY", "scope = :noop; MongoDB.delete(scope, 1)")

      body = """
      defmodule Shop.Commands do
        alias Cratis.Arc.MongoDB

        def clear(ctx, active?) do
          scope = MongoDB.collection(ctx, Shop.Order)
          #{block}
          MongoDB.delete_many(scope)
        end
      end
      """

      assert findings(dir, body) == [delete_many: "Order"]
    end
  end

  test "with qualifier bindings reach the do block but not else or following expressions", %{
    tmp_dir: dir
  } do
    body = """
    defmodule Shop.Commands do
      alias Cratis.Arc.MongoDB

      def clear(ctx, active?) do
        scope = MongoDB.collection(ctx, Shop.Order)

        with scope = MongoDB.collection(ctx, Shop.Customer),
             true <- (scope = MongoDB.collection(ctx, Shop.Note); MongoDB.delete_many(scope); active?) do
          MongoDB.delete(scope, 1)
        else
          false -> MongoDB.update(scope, 1, %{"$set" => %{active: false}})
        end

        MongoDB.delete_many(scope)
      end
    end
    """

    assert findings(dir, body) == [delete: "Customer", update: "Order", delete_many: "Order"]
  end

  for {kind, generator} <- [{"enumerable", "id <- INPUT"}, {"bitstring", "<<id <- INPUT>>"}] do
    test "for filters keep their bindings inside the #{kind} comprehension", %{tmp_dir: dir} do
      input = "(scope = MongoDB.collection(ctx, Shop.Note); MongoDB.delete_many(scope); ids)"
      generator = String.replace(unquote(generator), "INPUT", input)

      body = """
      defmodule Shop.Commands do
        alias Cratis.Arc.MongoDB

        def clear(ctx, ids) do
          scope = MongoDB.collection(ctx, Shop.Order)

          for #{generator},
              MongoDB.delete(scope, id),
              scope = MongoDB.collection(ctx, Shop.Customer) do
            MongoDB.delete(scope, id)
          end

          MongoDB.delete_many(scope)
        end
      end
      """

      assert findings(dir, body) == [delete: "Order", delete: "Customer", delete_many: "Order"]
    end
  end

  for {kind, ending} <- [
        {"inline into and uniq",
         "into: (MongoDB.delete_many(scope); []), uniq: true, do: MongoDB.delete(scope, id)"},
        {"block into and uniq",
         "into: (MongoDB.delete_many(scope); []), uniq: true do MongoDB.delete(scope, id) end"},
        {"reduce",
         "reduce: (MongoDB.delete_many(scope); 0) do count -> MongoDB.delete(scope, id); count + 1 end"}
      ] do
    test "for evaluates #{kind} options before its qualifiers", %{tmp_dir: dir} do
      body = """
      defmodule Shop.Commands do
        alias Cratis.Arc.MongoDB

        def clear(ctx, ids) do
          scope = MongoDB.collection(ctx, Shop.Order)

          for id <- ids, scope = MongoDB.collection(ctx, Shop.Customer),
              #{unquote(ending)}

          MongoDB.delete_many(scope)
        end
      end
      """

      assert findings(dir, body) == [
               delete_many: "Order",
               delete: "Customer",
               delete_many: "Order"
             ]
    end
  end

  for op <- ~w(&& || and or), form <- [:infix, :qualified] do
    test "#{form} #{op} keeps only the left side's bindings", %{tmp_dir: dir} do
      left = "(scope = MongoDB.collection(ctx, Shop.Order); active?)"

      right = """
      (
        MongoDB.delete(scope, 1)
        scope = MongoDB.collection(ctx, Shop.Customer)
        MongoDB.update(scope, 1, %{"$set" => %{active: false}})
        true
      )
      """

      expression =
        case unquote(form) do
          :infix -> "#{left} #{unquote(op)} #{right}"
          :qualified -> "Kernel.#{unquote(op)}(#{left}, #{right})"
        end

      body = """
      defmodule Shop.Commands do
        alias Cratis.Arc.MongoDB

        def clear(ctx, active?) do
          scope = MongoDB.collection(ctx, Shop.Note)
          MongoDB.delete_many(scope)
          #{expression}
          MongoDB.delete_many(scope)
        end
      end
      """

      assert findings(dir, body) == [delete: "Order", update: "Customer", delete_many: "Order"]
    end
  end

  test "a rebinding in a case clause does not affect its siblings", %{tmp_dir: dir} do
    body = """
    defmodule Shop.Commands do
      alias Cratis.Arc.MongoDB

      def clear(ctx, customers?) do
        scope = MongoDB.collection(ctx, Shop.Order)

        case customers? do
          true ->
            scope = MongoDB.collection(ctx, Shop.Customer)
            MongoDB.delete(scope, 1)

          false ->
            MongoDB.delete_many(scope)
        end
      end
    end
    """

    assert findings(dir, body) == [delete: "Customer", delete_many: "Order"]
  end

  test "a rebinding in keyword data still affects the next expression", %{tmp_dir: dir} do
    body = """
    defmodule Shop.Commands do
      alias Cratis.Arc.MongoDB

      def clear(ctx) do
        scope = MongoDB.collection(ctx, Shop.Order)
        MongoDB.delete(scope, 1)
        _options = [do: scope = :noop]
        MongoDB.delete_many(scope)
      end
    end
    """

    assert findings(dir, body) == [delete: "Order"]
  end

  test "follows a piped scope", %{tmp_dir: dir} do
    body = """
    defmodule Shop.Commands do
      alias Cratis.Arc.MongoDB

      def clear(ctx), do: ctx |> MongoDB.collection(Shop.Order) |> MongoDB.delete_many()
      def place(ctx, order), do: {ctx, Shop.Order} |> MongoDB.insert(order)
    end
    """

    assert Enum.sort(findings(dir, body)) == [delete_many: "Order", insert: "Order"]
  end

  test "follows an aliased model and an imported function", %{tmp_dir: dir} do
    body = """
    defmodule Shop.Commands do
      import Cratis.Arc.MongoDB
      alias Shop.Order, as: Purchase

      def place(ctx, order), do: insert({ctx, Purchase}, order)
    end
    """

    assert findings(dir, body) == [insert: "Order"]
  end

  test "follows an imported collection directly or through a variable", %{tmp_dir: dir} do
    body = """
    defmodule Shop.Commands do
      import Cratis.Arc.MongoDB, only: [collection: 2, delete_many: 1, insert: 2]

      def place(ctx, order), do: insert(collection(ctx, Shop.Order), order)

      def clear(ctx) do
        orders = collection(ctx, Shop.Order)
        delete_many(orders)
      end
    end
    """

    assert findings(dir, body) == [insert: "Order", delete_many: "Order"]
  end

  test "reports a document of a backed model", %{tmp_dir: dir} do
    body = """
    defmodule Shop.Commands do
      def place(scope), do: Cratis.Arc.MongoDB.insert(scope, %Shop.Order{})
    end
    """

    assert findings(dir, body) == [insert: "Order"]
  end

  test "reports a model backed in another file", %{tmp_dir: dir} do
    projection =
      "defmodule Shop.ShipmentProjection do\n  use Cratis.Chronicle.Projections.Projection, model: Shop.Shipment\nend\n"

    body =
      "defmodule Shop.Ship do\n  def go(ctx), do: Cratis.Arc.MongoDB.save({ctx, Shop.Shipment}, 1)\nend\n"

    assert findings(dir, body, [{"shipment.ex", projection}]) == [save: "Shipment"]
  end

  test "ignores reads", %{tmp_dir: dir} do
    body = """
    defmodule Shop.Queries do
      alias Cratis.Arc.MongoDB

      def all(ctx), do: MongoDB.all({ctx, Shop.Order})
      def one(ctx, id), do: MongoDB.find_by_id({ctx, Shop.Order}, id)
      def count(ctx), do: MongoDB.count({ctx, Shop.Order})
    end
    """

    assert findings(dir, body) == []
  end

  test "ignores a model Chronicle does not back", %{tmp_dir: dir} do
    body = """
    defmodule Shop.Notes do
      def add(ctx, note), do: Cratis.Arc.MongoDB.insert({ctx, Shop.Note}, note)
    end
    """

    assert findings(dir, body) == []
  end

  test "ignores a call of another module with the same function name", %{tmp_dir: dir} do
    body = """
    defmodule Shop.Other do
      def add(ctx, order), do: Other.Store.insert({ctx, Shop.Order}, order)
    end
    """

    assert findings(dir, body) == []
  end

  test "ignores a line that disables the rule", %{tmp_dir: dir} do
    body = """
    defmodule Shop.Commands do
      def place(ctx, order), do: Cratis.Arc.MongoDB.insert({ctx, Shop.Order}, order) # arc:disable ARCCHR0041
    end
    """

    assert findings(dir, body) == []
  end

  test "follows an aliased projection module", %{tmp_dir: dir} do
    projection = """
    defmodule Shop.ParcelProjection do
      alias Cratis.Chronicle.Projections.Projection
      use Projection, model: Shop.Parcel
    end
    """

    body =
      "defmodule Shop.Send do\n  def go(ctx), do: Cratis.Arc.MongoDB.save({ctx, Shop.Parcel}, 1)\nend\n"

    assert findings(dir, body, [{"parcel.ex", projection}]) == [save: "Parcel"]
  end

  for {declaration, kind} <- [
        {"from_event Shop.InvoiceRaised", "a type-level event"},
        {"def define(projection), do: projection", "define/1"}
      ] do
    test "reports a write to a model-bound read model declared with #{kind}", %{tmp_dir: dir} do
      model = """
      defmodule Shop.Invoice do
        use Cratis.Chronicle.ReadModels.ReadModel

        #{unquote(declaration)}

        schema do
          field :total, :integer
        end
      end
      """

      body =
        "defmodule Shop.Bill do\n  def go(ctx), do: Cratis.Arc.MongoDB.insert({ctx, Shop.Invoice}, 1)\nend\n"

      assert findings(dir, body, [{"invoice.ex", model}]) == [insert: "Invoice"]
    end
  end

  test "reports a write to a read model backed by a qualified schema declaration", %{tmp_dir: dir} do
    for {type_declaration, field_declaration} <- [
          {"Cratis.Chronicle.Schema.from_event Shop.InvoiceRaised", "field :total, :integer"},
          {"ChronicleSchema.from_event Shop.InvoiceRaised", "field :total, :integer"},
          {"", "ChronicleSchema.field :total, :integer, count: Shop.InvoiceRaised"}
        ] do
      model = """
      defmodule Shop.Invoice do
        use Cratis.Chronicle.ReadModels.ReadModel
        alias Cratis.Chronicle.Schema, as: ChronicleSchema
        require ChronicleSchema

        #{type_declaration}

        schema do
          #{field_declaration}
        end
      end
      """

      body =
        "defmodule Shop.Bill do\n  def go(ctx), do: Cratis.Arc.MongoDB.insert({ctx, Shop.Invoice}, 1)\nend\n"

      assert findings(dir, body, [{"invoice.ex", model}]) == [insert: "Invoice"]
    end
  end

  test "reports a write to a read model whose fields declare their events", %{tmp_dir: dir} do
    model = """
    defmodule Shop.Tally do
      use Cratis.Chronicle.ReadModels.ReadModel

      schema do
        field :count, :integer, count: Shop.ItemAdded
      end
    end
    """

    body =
      "defmodule Shop.Count do\n  def go(ctx), do: Cratis.Arc.MongoDB.update({ctx, Shop.Tally}, 1)\nend\n"

    assert findings(dir, body, [{"tally.ex", model}]) == [update: "Tally"]
  end

  test "ignores a read model without projection declarations", %{tmp_dir: dir} do
    model = """
    defmodule Shop.Draft do
      use Cratis.Chronicle.ReadModels.ReadModel

      schema do
        field :text, :string
      end
    end
    """

    body =
      "defmodule Shop.Write do\n  def go(ctx), do: Cratis.Arc.MongoDB.insert({ctx, Shop.Draft}, 1)\nend\n"

    assert findings(dir, body, [{"draft.ex", model}]) == []
  end

  test "reports a write in a test block and in top-level script code", %{tmp_dir: dir} do
    script = """
    defmodule Shop.CommandsTest do
      use ExUnit.Case

      test "seeds", %{ctx: ctx} do
        Cratis.Arc.MongoDB.insert({ctx, Shop.Order}, 1)
      end
    end

    Cratis.Arc.MongoDB.delete({:ctx, Shop.Customer}, 1)
    """

    assert Enum.sort(findings(dir, "", [{"seed_test.exs", script}])) == [
             delete: "Customer",
             insert: "Order"
           ]
  end

  test "the task fails for a path that does not exist", %{tmp_dir: dir} do
    missing = Path.join(dir, "no_such_dir")

    assert_raise Mix.Error, ~r/no_such_dir/, fn ->
      Mix.Tasks.Arc.ReadModelWrites.run([dir, missing, "--warn"])
    end
  end

  test "the task fails on a finding and succeeds with --warn", %{tmp_dir: dir} do
    findings(
      dir,
      "defmodule Shop.C do\n  def p(ctx), do: Cratis.Arc.MongoDB.insert({ctx, Shop.Order}, 1)\nend\n"
    )

    assert_raise Mix.Error, ~r/ARCCHR0041/, fn -> Mix.Tasks.Arc.ReadModelWrites.run([dir]) end
    assert is_nil(Mix.Tasks.Arc.ReadModelWrites.run([dir, "--warn"]))
  end
end
