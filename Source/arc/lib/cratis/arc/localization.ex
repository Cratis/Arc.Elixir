# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.Localization do
  @moduledoc """
  Reads and sets the UI language and looks up application messages. UI language
  does not affect formatting, serialization, identity, or stored data.
  """

  alias Cratis.Arc.Context
  alias Cratis.Arc.Localization.Catalog

  @doc "Returns the UI tag in a request or execution context, or `nil` when unset."
  @spec ui_language(Plug.Conn.t() | Context.t()) :: String.t() | nil
  def ui_language(%Plug.Conn{assigns: assigns}), do: assigns[:arc_ui_language]
  def ui_language(%Context{ui_language: tag}), do: tag

  @doc "Derives a context with an explicit UI tag. Pass the recipient's tag for background work."
  @spec with_ui_language(Context.t(), String.t() | nil) :: Context.t()
  def with_ui_language(%Context{} = ctx, tag) when is_binary(tag) or is_nil(tag),
    do: %{ctx | ui_language: tag}

  @doc "Looks up a registered message ID using the context's UI language and the host policy."
  @spec message(Context.t(), String.t()) :: {:ok, String.t()} | :error
  def message(%Context{application: nil}, _id), do: :error

  def message(%Context{application: app, ui_language: tag}, id) do
    %{localization: policy, message_catalog: catalog} = Cratis.Arc.Application.state(app)
    Catalog.lookup(catalog, policy, tag, id)
  end

  @doc false
  def descriptors_enabled?(%Context{application: nil}), do: false

  def descriptors_enabled?(%Context{application: app}),
    do: Cratis.Arc.Application.state(app).localization != nil
end
