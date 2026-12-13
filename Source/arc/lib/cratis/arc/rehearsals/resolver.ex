# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.Rehearsals.Resolver do
  @moduledoc """
  Resolves the rehearsal and the availability overrides of a request from its headers, under the trust rules:

    1. A rehearsal header sent more than once, or naming no possible rehearsal, is refused (`:malformed`).
    2. A verified v3 forwarded identity proof decides: the rehearsal, the overrides and the permission it covers.
    3. A development host accepts the headers as sent, with the `:widen` permission.
    4. Behind AuthProxy (signed forwarded identity enabled) without a v3 proof, a rehearsal is refused
       (`:not_proven`) and overrides are dropped: AuthProxy strips these headers from callers.
    5. Any other host asks the switching settings and policy: the rehearsal must be declared (`:undeclared`),
       rehearsal switching allowed (`:switching_not_allowed`), available to the caller (`:not_available`) and
       the caller authorized (`:forbidden`). The override permission is the caller's inside that rehearsal;
       a request in production runs as declared, its overrides are dropped.

  Overrides the caller may not apply, or that are sent more than once, are dropped, never refused.
  `x-cratis-branch` is never read.
  """

  alias Cratis.Arc.Availability.Overrides
  alias Cratis.Arc.{Principal, Rehearsals, Switching}
  alias Cratis.Arc.Rehearsals.{Context, Proof}

  @typedoc "Why a rehearsal was refused, see `t:Cratis.Arc.Rehearsals.refusal/0`."
  @type refusal :: Rehearsals.refusal()

  @doc """
  Resolves a request of a caller in `tenant`. `headers` are its request headers (lowercase names). Returns
  `{:ok, context, overrides_dropped?}` or `{:refused, refusal, requested_rehearsal}`.
  """
  @spec resolve(
          module(),
          [{String.t(), String.t()}],
          Principal.t(),
          Proof.t() | nil,
          String.t() | nil
        ) ::
          {:ok, Context.t(), boolean()} | {:refused, refusal(), String.t() | nil}
  def resolve(app, headers, %Principal{} = principal, proof, tenant \\ nil) do
    {requested, malformed?} = header(headers, Rehearsals.rehearsal_header())
    {overrides, overrides_malformed?} = header(headers, Rehearsals.overrides_header())
    overrides = if overrides_malformed?, do: nil, else: overrides

    cond do
      malformed? or (requested != nil and not Rehearsals.valid_name?(requested)) ->
        {:refused, :malformed, requested}

      match?(%Proof{}, proof) ->
        accept(
          app,
          proof.rehearsal,
          proof.overrides,
          permission(proof.permission),
          :proof,
          overrides_malformed?
        )

      Rehearsals.development?(app) ->
        accept(app, requested, overrides, :widen, :development, overrides_malformed?)

      signed_forwarding?(app) ->
        if requested == nil,
          do: accept(app, nil, nil, :none, :default, overrides != nil or overrides_malformed?),
          else: {:refused, :not_proven, requested}

      true ->
        by_policy(app, principal, tenant, requested, overrides, overrides_malformed?)
    end
  end

  defp by_policy(app, principal, tenant, requested, overrides, overrides_malformed?) do
    cond do
      requested == nil ->
        accept(app, nil, nil, :none, :default, overrides != nil or overrides_malformed?)

      Rehearsals.fetch(app, requested) == :error ->
        {:refused, :undeclared, requested}

      Switching.options(app)[:allow_rehearsal_switching] != true ->
        {:refused, :switching_not_allowed, requested}

      true ->
        {:ok, rehearsal} = Rehearsals.fetch(app, requested)
        caller = Switching.caller(app, principal, tenant)

        case Switching.refusal_for(app, caller, rehearsal) do
          nil ->
            permission = Switching.override_permission(app, caller, rehearsal)
            accept(app, rehearsal.name, overrides, permission, :policy, overrides_malformed?)

          refusal ->
            {:refused, refusal, requested}
        end
    end
  end

  defp accept(app, name, overrides, permission, trust, dropped?) do
    case lookup(app, name) do
      :error ->
        {:refused, :undeclared, name}

      {:ok, rehearsal} ->
        {overrides, dropped?} =
          if permission == :none and overrides != nil,
            do: {nil, true},
            else: {overrides, dropped?}

        context = %Context{
          rehearsal: rehearsal,
          overrides: overrides,
          permission: permission,
          trust: trust
        }

        {:ok, context, dropped?}
    end
  end

  defp lookup(_app, nil), do: {:ok, nil}
  defp lookup(app, name), do: Rehearsals.fetch(app, name)

  defp permission(value) do
    case Overrides.parse_permission(value) do
      {:ok, permission} -> permission
      :error -> :none
    end
  end

  defp signed_forwarding?(app),
    do: get_in(Cratis.Arc.Application.state(app).config, [:forwarded_identity, :enabled]) == true

  # One value is the header; a blank one is no header; several are malformed.
  defp header(headers, name) do
    values = for {key, value} <- headers, String.downcase(key) == name, do: String.trim(value)

    case values do
      [] -> {nil, false}
      [""] -> {nil, false}
      [value] -> {value, false}
      _several -> {nil, true}
    end
  end
end
