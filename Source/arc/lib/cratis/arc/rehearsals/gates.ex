# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.Rehearsals.Gates do
  @moduledoc """
  The gates a rehearsal declares for selecting it, and for overriding availability inside it, the way commands
  and queries are gated: availability first (\"is it there for you\"), then authorization (\"are you allowed\").

    * `available:` - the same words as `available` on a command (`for:`, `not:`, `with:`, `when:`), one line or a
      list of lines that must all hold
    * `authorize:` - the name of a policy in the application's `policies:` (an atom or a string), `:authenticated`,
      or the keyword list `authorize` takes on a command (`roles:`, `policy:`)

  The caller's audiences are evaluated as in production: its tenant, user and system grants only. Neither the
  rehearsal's preset nor rehearsal-level grants count, so a rehearsal never grants access to itself.
  """

  require Logger

  alias Cratis.Arc.{Authorization, Availability, Context}
  alias Cratis.Arc.Availability.Declaration

  @typedoc "Whether a caller may select a rehearsal, or apply its override permission."
  @type access :: :selectable | :not_available | :forbidden

  @doc """
  Decides the gates for a caller: an authenticated caller passes when the availability gate holds for it (else
  `:not_available`) and it satisfies the authorization (else `:forbidden`). Declaring neither gate, or an
  anonymous caller, is `:forbidden`. `subject` is what a policy is asked about: the rehearsal.

  `caller` is the caller in production (`Cratis.Arc.Switching.caller/3`).
  """
  @spec decide(Context.t(), map() | nil, Authorization.requirement() | nil, term()) :: access()
  def decide(caller, availability, authorization, subject)
  def decide(_caller, nil, nil, _subject), do: :forbidden

  def decide(%Context{principal: %{authenticated?: false}}, _availability, _auth, _subject),
    do: :forbidden

  def decide(%Context{} = caller, availability, authorization, subject) do
    cond do
      availability != nil and not Availability.available_to?(caller, availability) ->
        :not_available

      authorization != nil and not authorized?(caller, authorization, subject) ->
        :forbidden

      true ->
        :selectable
    end
  end

  defp authorized?(caller, authorization, subject) do
    Authorization.check(authorization, caller, subject) == :ok
  rescue
    exception ->
      Logger.error(
        "The authorization of a rehearsal failed and the caller was refused: #{Exception.message(exception)}"
      )

      false
  end

  @doc false
  @spec availability!(String.t(), term(), keyword()) :: map() | nil
  def availability!(_name, nil, _opts), do: nil
  def availability!(_name, [], _opts), do: nil

  def availability!(name, lines, opts) when is_list(lines) do
    gate =
      try do
        Declaration.gate(lines)
      rescue
        exception in ArgumentError ->
          reraise ArgumentError,
                  "The availability of the rehearsal '#{name}': #{Exception.message(exception)}",
                  __STACKTRACE__
      end

    case Keyword.fetch(opts, :availability) do
      :error ->
        :ok

      {:ok, nil} ->
        raise ArgumentError,
              "The rehearsal '#{name}' declares `available:`, but the application configures no availability"

      {:ok, definition} ->
        references!(name, gate, definition)
    end

    gate
  end

  def availability!(name, other, _opts),
    do:
      raise(
        ArgumentError,
        "The availability of the rehearsal '#{name}' is a keyword list of availability words, got #{inspect(other)}"
      )

  defp references!(name, gate, definition) do
    audiences = MapSet.new(definition.audiences, & &1["name"])
    blocks = MapSet.new(definition.blocks, & &1["name"])

    for {kind, reference} <- references(gate) do
      known? = if kind == :block, do: blocks, else: audiences

      unless MapSet.member?(known?, reference) do
        raise ArgumentError,
              "The rehearsal '#{name}' is available #{if kind == :block, do: "with the block", else: "for the audience"} " <>
                "'#{reference}', which the availability definition does not declare"
      end
    end

    :ok
  end

  defp references(%{"kind" => kind, "audience" => audience}) when kind in ["for", "not"],
    do: [{:audience, audience}]

  defp references(%{"kind" => "with", "block" => block}), do: [{:block, block}]
  defp references(%{"items" => items}), do: Enum.flat_map(items, &references/1)
  defp references(_other), do: []

  @doc false
  @spec authorization!(String.t(), term(), keyword()) :: Authorization.requirement() | nil
  def authorization!(_name, nil, _opts), do: nil

  def authorization!(_name, :authenticated, _opts), do: Authorization.normalize(:authenticated)

  def authorization!(name, policy, opts)
      when (is_atom(policy) and policy not in [true, false]) or is_binary(policy),
      do: authorization!(name, [policy: policy], opts)

  def authorization!(name, requirement, opts) when is_list(requirement) do
    unless Keyword.keyword?(requirement) and
             Keyword.keys(requirement) -- [:roles, :policy, :authenticated] == [] do
      raise ArgumentError,
            "The rehearsal '#{name}' authorizes with #{inspect(requirement)}; expected a policy name or `roles:`, `policy:` or `authenticated:`"
    end

    requirement = Authorization.normalize(requirement)

    case {requirement.policy, Keyword.fetch(opts, :policies)} do
      {nil, _} -> requirement
      {_policy, :error} -> requirement
      {policy, {:ok, policies}} -> %{requirement | policy: registered!(name, policy, policies)}
    end
  end

  def authorization!(name, other, _opts),
    do:
      raise(
        ArgumentError,
        "The rehearsal '#{name}' authorizes with #{inspect(other)}; expected a policy name or a keyword list"
      )

  # The policy as the application registers it; a string names it without regard to the atom.
  defp registered!(name, policy, policies) do
    found =
      Enum.find_value(policies || [], fn {key, _module} ->
        if key == policy or to_string(key) == to_string(policy), do: key
      end)

    found ||
      raise ArgumentError,
            "The rehearsal '#{name}' authorizes with the policy #{inspect(policy)}, which the application does not register in `policies:`"
  end
end
