# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Counters.Counting.Counters do
  @moduledoc "Queries over counters."

  use Cratis.Arc.ReadModel, model: Counters.Counter

  query :counter, params: [id: :uuid], many: false do
    Cratis.Chronicle.read_model(Counters.Counter, id, ctx.chronicle)
  end

  observe :live_counter, params: [id: :uuid], many: false, watch: [Counters.Counter] do
    Cratis.Chronicle.read_model(Counters.Counter, id, ctx.chronicle)
  end
end
