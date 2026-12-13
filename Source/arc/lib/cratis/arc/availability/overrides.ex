# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.Availability.Overrides do
  @moduledoc """
  Availability overrides: what one caller switches on or off for its own request, on top of the gates, the
  grants it really holds and the preset of the rehearsal it runs in. They travel with every request in the
  `x-cratis-availability-overrides` header. Arc never keeps them and they never change what anyone else sees.

    * `enabled_audiences` - audiences the caller is treated as holding
    * `disabled_audiences` - audiences the caller is treated as not holding. Wins over the enabled ones
    * `enabled_paths` - module, feature and slice paths (`"Fleet/Billing"`) available whatever their gates say
    * `disabled_paths` - paths that are not available. Wins over the enabled ones

  A suspension is never overridden. How far the overrides may change anything is the caller's permission:
  `:none` drops them, `:narrow` keeps only what switches off, `:widen` keeps everything.

  ## The v1 encoding

  The overrides are encoded against the entries of the application (`manifest/1`): the declared audiences
  sorted ordinal and prefixed `audience:`, followed by every module, feature and slice path sorted ordinal and
  prefixed `part:`. The manifest version is the first 16 lowercase hexadecimal characters of the SHA-256 of
  the entries joined by a line feed. Every entry gets two bits in entry order, packed least significant bit
  first into bytes: `00` none, `01` on, `10` off, `11` reserved. The text is
  `v1.<manifestVersion>.<base64url bytes without padding>`; trailing zero bytes may be left out.

      iex> manifest = Cratis.Arc.Availability.Overrides.manifest(["Plus", "Preview"], ["Fleet", "Fleet/Billing"])
      iex> manifest.version
      "69cd5d8b63aa83f5"
      iex> Cratis.Arc.Availability.Overrides.encode(manifest, %{"audience:Plus" => :on, "part:Fleet/Billing" => :off})
      "v1.69cd5d8b63aa83f5.gQ"
  """

  import Bitwise

  alias Cratis.Arc.Structure

  defstruct enabled_audiences: [], disabled_audiences: [], enabled_paths: [], disabled_paths: []

  @type t :: %__MODULE__{
          enabled_audiences: [String.t()],
          disabled_audiences: [String.t()],
          enabled_paths: [String.t()],
          disabled_paths: [String.t()]
        }

  @typedoc "The entries overrides are encoded against, and their version."
  @type manifest :: %{entries: [String.t()], version: String.t()}

  @typedoc "Why a text could not be decoded."
  @type failure ::
          :malformed | :unsupported_encoding | :manifest_version_mismatch | :reserved_value

  @typedoc "How far a caller may override availability."
  @type permission :: :none | :narrow | :widen

  @version "v1"
  @maximum_length 16_384
  @audience_prefix "audience:"
  @part_prefix "part:"

  @doc "Overrides that change nothing."
  @spec none() :: t()
  def none, do: %__MODULE__{}

  @doc "Whether the overrides change nothing."
  @spec empty?(t()) :: boolean()
  def empty?(%__MODULE__{} = overrides), do: overrides == none()

  @doc """
  The manifest overrides are encoded against: the declared audience names and the module, feature and slice
  paths, each list de-duplicated and sorted ordinal.
  """
  @spec manifest([String.t()], [String.t()]) :: manifest()
  def manifest(audiences, paths) do
    entries =
      Enum.map(audiences |> Enum.uniq() |> Enum.sort(), &(@audience_prefix <> &1)) ++
        Enum.map(paths |> Enum.uniq() |> Enum.sort(), &(@part_prefix <> &1))

    hash = :crypto.hash(:sha256, Enum.join(entries, "\n"))
    %{entries: entries, version: hash |> Base.encode16(case: :lower) |> binary_part(0, 16)}
  end

  @doc """
  The manifest of the parts and the definition of an application's availability: every module, feature and
  slice path of every command and query.
  """
  @spec manifest_of([String.t()], [map()]) :: manifest()
  def manifest_of(audiences, parts) do
    paths =
      Enum.flat_map(parts, fn part ->
        segments = Structure.location_segments(part.module, part.feature, part.slice)
        for count <- 1..length(segments)//1, do: segments |> Enum.take(count) |> Enum.join("/")
      end)

    manifest(audiences, paths)
  end

  @doc """
  Encodes switches against a manifest. `switches` maps entries (`"audience:Plus"`, `"part:Fleet"`) to `:on`,
  `:off` or `:none`; entries the manifest does not hold are left out.
  """
  @spec encode(manifest(), %{optional(String.t()) => :on | :off | :none}) :: String.t()
  def encode(%{entries: entries, version: version}, switches) do
    size = div(length(entries) * 2 + 7, 8)

    bytes =
      entries
      |> Enum.with_index()
      |> Enum.reduce(:array.new(size, default: 0), fn {entry, index}, bytes ->
        case Map.get(switches, entry, :none) do
          :none -> bytes
          switch -> set(bytes, index, value(switch))
        end
      end)
      |> :array.to_list()
      |> Enum.reverse()
      |> Enum.drop_while(&(&1 == 0))
      |> Enum.reverse()
      |> :erlang.list_to_binary()

    "#{@version}.#{version}.#{Base.url_encode64(bytes, padding: false)}"
  end

  defp set(bytes, index, value) do
    slot = div(index, 4)
    :array.set(slot, :array.get(slot, bytes) ||| value <<< shift(index), bytes)
  end

  defp value(:on), do: 1
  defp value(:off), do: 2

  defp shift(index), do: rem(index, 4) * 2

  @doc """
  Decodes a text against a manifest. Returns `{:ok, overrides}` or `{:error, failure}`: a malformed text, an
  encoding other than v1, another manifest version or a reserved value. A failure never fails a request; the
  overrides are dropped.
  """
  @spec decode(String.t() | nil, manifest()) :: {:ok, t()} | {:error, failure()}
  def decode(text, %{entries: entries, version: version}) when is_binary(text) do
    with true <- byte_size(text) <= @maximum_length,
         [encoding, manifest_version, bits] <- String.split(text, "."),
         :ok <- encoding(encoding),
         true <- Regex.match?(~r/\A[0-9a-f]{16}\z/, manifest_version),
         :ok <- same_version(manifest_version, version),
         {:ok, bytes} <- base64url(bits),
         true <- byte_size(bytes) <= div(length(entries) * 2 + 7, 8),
         false <- bits_beyond?(bytes, length(entries)) do
      switches(bytes, entries)
    else
      {:error, failure} -> {:error, failure}
      _ -> {:error, :malformed}
    end
  end

  def decode(_text, _manifest), do: {:error, :malformed}

  defp encoding(@version), do: :ok
  defp encoding(_other), do: {:error, :unsupported_encoding}

  defp same_version(version, version), do: :ok
  defp same_version(_sent, _current), do: {:error, :manifest_version_mismatch}

  # Only the canonical spelling is accepted: the unused bits of the last character must be zero.
  defp base64url(text) do
    with true <- rem(byte_size(text), 4) != 1,
         true <- Regex.match?(~r/\A[A-Za-z0-9_-]*\z/, text),
         {:ok, bytes} <- Base.url_decode64(text, padding: false),
         true <- Base.url_encode64(bytes, padding: false) == text do
      {:ok, bytes}
    else
      _ -> :error
    end
  end

  defp bits_beyond?(<<>>, _entries), do: false

  defp bits_beyond?(bytes, entries) do
    used = entries * 2

    if byte_size(bytes) * 8 <= used do
      false
    else
      last = :binary.last(bytes)
      used_in_last = used - (byte_size(bytes) - 1) * 8
      if used_in_last <= 0, do: last != 0, else: last >>> used_in_last != 0
    end
  end

  defp switches(bytes, entries) do
    entries
    |> Enum.with_index()
    |> Enum.take(byte_size(bytes) * 4)
    |> Enum.reduce_while({:ok, none()}, fn {entry, index}, {:ok, acc} ->
      case :binary.at(bytes, div(index, 4)) >>> shift(index) &&& 3 do
        0 -> {:cont, {:ok, acc}}
        3 -> {:halt, {:error, :reserved_value}}
        value -> {:cont, {:ok, add(acc, entry, value == 1)}}
      end
    end)
    |> case do
      {:ok, overrides} -> {:ok, normalize(overrides)}
      error -> error
    end
  end

  defp add(acc, @audience_prefix <> audience, true),
    do: %{acc | enabled_audiences: [audience | acc.enabled_audiences]}

  defp add(acc, @audience_prefix <> audience, false),
    do: %{acc | disabled_audiences: [audience | acc.disabled_audiences]}

  defp add(acc, @part_prefix <> path, true),
    do: %{acc | enabled_paths: [path | acc.enabled_paths]}

  defp add(acc, @part_prefix <> path, false),
    do: %{acc | disabled_paths: [path | acc.disabled_paths]}

  defp add(acc, _entry, _on?), do: acc

  @doc "Cleans overrides: blanks and duplicates removed, every list sorted."
  @spec normalize(t()) :: t()
  def normalize(%__MODULE__{} = overrides) do
    %__MODULE__{
      enabled_audiences: clean(overrides.enabled_audiences),
      disabled_audiences: clean(overrides.disabled_audiences),
      enabled_paths: clean(overrides.enabled_paths),
      disabled_paths: clean(overrides.disabled_paths)
    }
  end

  defp clean(values) do
    values
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
    |> Enum.sort()
  end

  @doc """
  What a permission lets the overrides change: everything with `:widen`, only what switches off with
  `:narrow`, nothing with `:none`.
  """
  @spec permitted_by(t(), permission()) :: t()
  def permitted_by(%__MODULE__{} = overrides, :widen), do: overrides

  def permitted_by(%__MODULE__{} = overrides, :narrow),
    do: %{overrides | enabled_audiences: [], enabled_paths: []}

  def permitted_by(%__MODULE__{}, _none), do: none()

  @doc """
  What the overrides say about a part (a map with `:module`, `:feature` and `:slice`): `:off`, `:on` or
  `:none`. A path covers everything beneath it, and off wins over on.
  """
  @spec switch(t(), map()) :: :off | :on | :none
  def switch(%__MODULE__{enabled_paths: [], disabled_paths: []}, _part), do: :none

  def switch(%__MODULE__{} = overrides, part) do
    segments = Structure.location_segments(part.module, part.feature, part.slice)

    cond do
      Enum.any?(overrides.disabled_paths, &Structure.within?(segments, &1)) -> :off
      Enum.any?(overrides.enabled_paths, &Structure.within?(segments, &1)) -> :on
      true -> :none
    end
  end

  @doc "The audiences a caller holds once the overrides are applied to what it holds."
  @spec audiences(t(), [String.t()]) :: [String.t()]
  def audiences(%__MODULE__{} = overrides, held),
    do: Enum.uniq(held ++ overrides.enabled_audiences) -- overrides.disabled_audiences

  @doc "The overrides as the wire shows them."
  @spec to_wire(t()) :: map()
  def to_wire(%__MODULE__{} = overrides) do
    %{
      "enabledAudiences" => overrides.enabled_audiences,
      "disabledAudiences" => overrides.disabled_audiences,
      "enabledPaths" => overrides.enabled_paths,
      "disabledPaths" => overrides.disabled_paths
    }
  end

  @doc "Reads a permission from its wire form: `\"none\"`, `\"narrow\"` or `\"widen\"`; `:error` otherwise."
  @spec parse_permission(term()) :: {:ok, permission()} | :error
  def parse_permission("none"), do: {:ok, :none}
  def parse_permission("narrow"), do: {:ok, :narrow}
  def parse_permission("widen"), do: {:ok, :widen}
  def parse_permission(_other), do: :error

  @doc "The wire form of a permission."
  @spec permission_to_wire(permission()) :: String.t()
  def permission_to_wire(:narrow), do: "narrow"
  def permission_to_wire(:widen), do: "widen"
  def permission_to_wire(_none), do: "none"
end
