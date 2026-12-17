# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Mix.Tasks.Arc.ReadModelWrites do
  @shortdoc "Finds writes to Chronicle-backed read models (ARCCHR0041)"

  @moduledoc """
  Finds application code that writes a Chronicle-backed read model through its MongoDB collection.

      mix arc.read_model_writes
      mix arc.read_model_writes lib test
      mix arc.read_model_writes --warn

  Without paths it checks `lib`. It exits with a failure when it finds a write; `--warn` reports the findings and
  succeeds. See `Cratis.Arc.MongoDB.ReadModelWrites` for what it recognizes.
  """

  use Mix.Task

  alias Cratis.Arc.MongoDB.ReadModelWrites

  @impl Mix.Task
  def run(args) do
    {options, paths} = OptionParser.parse!(args, strict: [warn: :boolean])
    findings = ReadModelWrites.check(if paths == [], do: ["lib"], else: paths)

    Enum.each(findings, &Mix.shell().info(ReadModelWrites.format(&1)))

    if findings != [] and not Keyword.get(options, :warn, false) do
      Mix.raise(
        "#{length(findings)} write(s) to Chronicle-backed read models (#{ReadModelWrites.rule()})"
      )
    end
  end
end
