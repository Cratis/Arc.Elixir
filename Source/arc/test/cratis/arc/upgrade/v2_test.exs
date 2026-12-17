# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.Upgrade.V2Test do
  use ExUnit.Case, async: true

  alias Cratis.Arc.Upgrade.V2

  test "turns @query and @observe functions into blocks and removes types:" do
    source = """
    defmodule MyApp.Authors.Listing do
      # Queries over authors.
      use Cratis.Arc.ReadModel, model: MyApp.Author, types: [id: :uuid]

      @doc "One author."
      @query params: [id: :uuid], many: false
      def author(%{id: id}, ctx), do: MyApp.read(id, ctx)

      @observe many: true, watch: [MyApp.Author]
      def live(%{id: author_id}, context) do
        MyApp.all(author_id, context)
      end
    end
    """

    assert {output, [notice]} = V2.rewrite(source)

    assert output == """
           defmodule MyApp.Authors.Listing do
             # Queries over authors.
             use Cratis.Arc.ReadModel, model: MyApp.Author

             @doc "One author."
             query :author, params: [id: :uuid], many: false do
               MyApp.read(id, ctx)
             end

             observe :live, many: true, watch: [MyApp.Author] do
               %{id: author_id} = args
               context = ctx
               MyApp.all(author_id, context)
             end
           end
           """

    assert notice =~ "removed types: [id: :uuid]"
  end

  test "warns about a multi-clause query without changing its module" do
    source = """
    defmodule MyApp.Authors.Listing do
      use Cratis.Arc.ReadModel, model: MyApp.Author

      @query params: [id: :uuid], many: false
      def author(%{id: nil}, _ctx), do: nil
      def author(%{id: id}, ctx), do: MyApp.read(id, ctx)
    end
    """

    assert {output, [warning]} = V2.rewrite(source)
    assert warning =~ "MyApp.Authors.Listing.author"
    assert output == source
  end
end
