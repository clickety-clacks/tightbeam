defmodule Mix.Tasks.Tightbeam.Init do
  use Mix.Task

  @shortdoc "Initialize the Tightbeam identity repository"

  @impl Mix.Task
  def run(args) do
    {options, positional, invalid} =
      OptionParser.parse(args, strict: [base_dir: :string], aliases: [])

    if positional != [] or invalid != [] do
      Mix.raise("usage: mix tightbeam.init [--base-dir DIR]")
    end

    base_dir = Tightbeam.BaseDir.resolve(options[:base_dir])

    case Tightbeam.Archetypes.init_identity!(base_dir) do
      :initialized -> Mix.shell().info("Initialized #{Path.join(base_dir, "identity")}")
      :noop -> Mix.shell().info("Identity repository already initialized")
    end
  end
end
