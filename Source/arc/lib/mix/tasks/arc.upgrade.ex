# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Mix.Tasks.Arc.Upgrade do
  @shortdoc "Rewrites an application written for cratis_arc 1.x to 2.0"

  @moduledoc """
  Rewrites an application's code from `cratis_arc` 1.x to 2.0, and from `cratis_chronicle` 4.x to
  5.0, which Arc 2.0 requires. Bump `{:cratis_arc, "~> 2.0"}`, run `mix deps.get`, then:

      mix arc.upgrade

  Like `mix chronicle.upgrade`, the task does not compile your application, which does not compile
  against the new versions until it has run. It rewrites `lib` and `test` (or the paths you give),
  formats the files it changed and prints everything that needs a person.

    * The Chronicle 5.0 rewrite, see `Mix.Tasks.Chronicle.Upgrade`.
    * `@query` and `@observe` become `query` and `observe` blocks, and the `types:` option of
      `use Cratis.Arc.ReadModel` is removed. See `Cratis.Arc.Upgrade.V2`.

  ## Options

    * `--dry-run` — list the files that would change and the notices, without writing.

  ## Exit codes

    * `0` — rewritten (or nothing to do).
    * `1` — rewritten, with notices to act on before the application compiles.
  """

  use Mix.Task

  @impl Mix.Task
  def run(args) do
    {opts, paths} = OptionParser.parse!(args, strict: [dry_run: :boolean])
    paths = if paths == [], do: ["lib", "test"], else: paths
    dry_run? = Keyword.get(opts, :dry_run, false)
    {changed, notices} = execute(paths, dry_run?)

    shell = Mix.shell()
    Enum.each(changed, &shell.info("rewrote #{&1}"))
    Enum.each(notices, &shell.error/1)

    unless dry_run? or changed == [] do
      Mix.Task.run("format", changed)
    end

    shell.info("#{length(changed)} file(s) rewritten, #{length(notices)} notice(s).")
    if notices != [], do: System.halt(1)
  end

  @doc false
  @spec execute([String.t()], boolean()) :: {[String.t()], [String.t()]}
  def execute(paths, dry_run?) do
    paths
    |> Enum.flat_map(&files/1)
    |> Enum.reduce({[], []}, fn path, {changed, notices} ->
      source = File.read!(path)
      {content, file_notices} = rewrite(source)
      file_notices = Enum.map(file_notices, &"#{path}: #{&1}")

      if content == source do
        {changed, notices ++ file_notices}
      else
        unless dry_run?, do: File.write!(path, content)
        {changed ++ [path], notices ++ file_notices}
      end
    end)
  end

  @doc false
  @spec rewrite(String.t()) :: {String.t(), [String.t()]}
  def rewrite(source) do
    {chronicle, chronicle_notices} = Mix.Tasks.Chronicle.Upgrade.rewrite(source)
    {arc, arc_notices} = Cratis.Arc.Upgrade.V2.rewrite(chronicle)
    {arc, chronicle_notices ++ arc_notices}
  end

  defp files(path) do
    cond do
      File.dir?(path) -> Path.wildcard(Path.join(path, "**/*.{ex,exs}"))
      File.regular?(path) -> [path]
      true -> []
    end
  end
end
