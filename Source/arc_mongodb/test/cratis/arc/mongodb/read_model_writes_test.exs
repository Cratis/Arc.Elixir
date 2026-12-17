# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.MongoDB.ReadModelWritesTest do
  use ExUnit.Case, async: true

  alias Cratis.Arc.MongoDB.ReadModelWrites

  @models """
  defmodule Shop.OrderProjection do
    use Cratis.Chronicle.Projection, model: Shop.Order
  end

  defmodule Shop.CustomerReducer do
    use Cratis.Chronicle.Reducer, model: Shop.Customer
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
      "defmodule Shop.ShipmentProjection do\n  use Cratis.Chronicle.Projection, model: Shop.Shipment\nend\n"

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

  test "the task fails on a finding and succeeds with --warn", %{tmp_dir: dir} do
    findings(
      dir,
      "defmodule Shop.C do\n  def p(ctx), do: Cratis.Arc.MongoDB.insert({ctx, Shop.Order}, 1)\nend\n"
    )

    assert_raise Mix.Error, ~r/ARCCHR0041/, fn -> Mix.Tasks.Arc.ReadModelWrites.run([dir]) end
    assert is_nil(Mix.Tasks.Arc.ReadModelWrites.run([dir, "--warn"]))
  end
end
