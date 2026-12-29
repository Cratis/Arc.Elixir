# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.MongoDB.Redact do
  @moduledoc """
  Keeps a credential out of what is printed. A connection string carries the password of its user, and the options and
  the answers of a resolver carry that string, so they are inspected, logged and shown in a crash report (a `GenServer.call`
  that exits prints the message it sent) without it: `mongodb+srv://user:secret@host` is shown as `mongodb+srv://user:*****@host`.
  """

  @mask "*****"

  @doc "The connection string with the password of its user replaced by a mask; anything that is not a string is left as it is."
  @spec connection_string(term()) :: term()
  def connection_string(url) when is_binary(url) do
    Regex.replace(~r{^(mongodb(?:\+srv)?://[^:/@]*):[^@/]*@}, url, "\\1:#{@mask}@")
  end

  def connection_string(other), do: other

  @doc "An identity (`%{user_name:, password:}`) with its password and token masked."
  @spec identity(term()) :: term()
  def identity(%{} = identity) do
    Enum.reduce([:password, :access_token], identity, fn key, acc ->
      if Map.get(acc, key), do: Map.put(acc, key, @mask), else: acc
    end)
  end

  def identity(other), do: other
end

defimpl Inspect, for: Cratis.Arc.MongoDB.Options do
  def inspect(options, inspect_opts) do
    options
    |> Map.from_struct()
    |> Map.update!(:server, &Cratis.Arc.MongoDB.Redact.connection_string/1)
    |> then(&Inspect.Any.inspect(struct(Cratis.Arc.MongoDB.Options, &1), inspect_opts))
  end
end

defimpl Inspect, for: Cratis.Arc.MongoDB.ResolvedConnection do
  def inspect(resolved, inspect_opts) do
    resolved
    |> Map.update!(:connection_string, &Cratis.Arc.MongoDB.Redact.connection_string/1)
    |> Map.update!(:identity, &Cratis.Arc.MongoDB.Redact.identity/1)
    |> Inspect.Any.inspect(inspect_opts)
  end
end
