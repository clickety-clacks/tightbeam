defmodule Tightbeam.E2E.PiCli do
  @moduledoc "The pi CLI, for tests that need Pi on `PATH`."

  alias Tightbeam.E2E

  @doc """
  Installs it once per run from the compatibility harness's pin, runs it once so
  its first start is warm, and returns the folder it is in.
  """
  def install! do
    dir = Path.join(E2E.config().run_root, "pi-launch-cli")
    pi = Path.join(dir, "node_modules/.bin/pi")
    pins = Path.expand("../../compat/harklight/harness.py", __DIR__)

    :global.trans({{__MODULE__, :install}, self()}, fn ->
      unless File.exists?(pi) do
        [_, package] = Regex.run(~r/^PI_PACKAGE = "([^"]+)"/m, File.read!(pins))
        home = Path.join(dir, "home")
        File.mkdir_p!(home)

        {out, code} =
          System.cmd("npm", ["install", "--prefix", dir, package],
            env: [{"HOME", home}],
            stderr_to_stdout: true
          )

        if code != 0,
          do:
            raise("could not install #{package} (exit #{code}): #{String.slice(out, -800, 800)}")

        {out, code} = System.cmd(pi, ["--version"], env: [{"HOME", home}], stderr_to_stdout: true)
        if code != 0, do: raise("the installed pi CLI did not run (exit #{code}): #{out}")
      end
    end)

    Path.dirname(pi)
  end
end
