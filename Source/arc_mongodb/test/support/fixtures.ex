# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule MongoFixtures.Isbn do
  use Cratis.Chronicle.Concept, type: :string
end

defmodule MongoFixtures.Books.Book do
  use Cratis.Arc.MongoDB.Document,
    collection: "books",
    types: [id: :uuid, published: :date, added: :datetime, isbn: MongoFixtures.Isbn]

  defstruct id: "",
            title: "",
            authors: [],
            published: nil,
            added: nil,
            rating: 0.0,
            copies: 0,
            isbn: nil,
            extra: %{}
end

defmodule MongoFixtures.Shelf do
  # No `use Cratis.Arc.MongoDB.Document`: any struct is a document, named by the policy.
  defstruct id: "", label: "", display_name: "", tags: nil
end

defmodule MongoFixtures.Books.Listing.Books do
  @moduledoc "Queries over books."
  use Cratis.Arc.ReadModel, model: MongoFixtures.Books.Book

  alias MongoFixtures.Books.Book

  query :all_books, many: true do
    {:ok, Cratis.Arc.MongoDB.page({ctx, Book}, %{})}
  end

  observe :live_books, many: true, watch: [Cratis.Arc.MongoDB.watch(Book)] do
    {:ok, Cratis.Arc.MongoDB.all({ctx, Book}, sort: [title: :asc])}
  end
end

defmodule MongoFixtures.App do
  use Cratis.Arc.Application,
    otp_app: :cratis_arc_mongodb,
    artifacts: [MongoFixtures.Books.Listing.Books],
    rehearsals: [[name: "Staging"]]
end
