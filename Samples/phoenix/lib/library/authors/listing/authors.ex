# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Library.Authors.Listing.Authors do
  @moduledoc "Queries over authors."

  use Cratis.Arc.ReadModel, model: Library.Authors.Author

  alias Library.Authors.Author

  @doc "All authors."
  query :all_authors, many: true do
    Cratis.Chronicle.all(Author, ctx.chronicle)
  end

  @doc "One author by id."
  query :author_by_id, params: [id: :uuid], many: false do
    Cratis.Chronicle.read_model(Author, id, ctx.chronicle)
  end

  @doc "All authors, kept current: re-runs whenever Chronicle changes an author."
  observe :live_authors, many: true, watch: [Author] do
    Cratis.Chronicle.all(Author, ctx.chronicle)
  end
end
