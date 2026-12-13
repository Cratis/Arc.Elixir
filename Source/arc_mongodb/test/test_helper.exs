# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

url = System.get_env("MONGODB_URL", "mongodb://localhost:27017/?directConnection=true")

mongodb =
  if Cratis.Arc.MongoDB.Test.available?(url) do
    []
  else
    IO.puts("No MongoDB answers at #{url}: the :mongodb tests are skipped.")
    [:mongodb]
  end

# The :chronicle_kernel specs run against a real Chronicle kernel, whose MongoDB is MONGODB_URL:
#
#   docker run -d -p 27017:27017 -p 35000:35000 cratis/chronicle:latest-development
#   CHRONICLE_INTEGRATION_CONNECTION_STRING=chronicle://chronicle-dev-client:chronicle-dev-secret@localhost:35000 \
#     mix test --only chronicle_kernel
kernel =
  if System.get_env("CHRONICLE_INTEGRATION_CONNECTION_STRING") in [nil, ""],
    do: [:chronicle_kernel],
    else: []

ExUnit.configure(exclude: mongodb ++ kernel)
ExUnit.start()
