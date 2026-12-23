defmodule Tightbeam.E2E.ArchetypeSandbox do
  @moduledoc """
  A probe an agent runs with its shell tool to show what its archetype's sandbox
  lets it reach. Each check prints `<name>=<exit status>` and its output goes to
  a file of that name; the results are written in the agent's own workdir.
  """

  @doc "A manifest for an archetype with this `[sandbox]` text, placeable on `hosts`."
  def manifest(name, sandbox, hosts \\ []) do
    where = if hosts == [], do: "", else: "where = #{inspect(hosts)}"

    """
    name = "#{name}"
    #{where}
    skills = []

    [guidance]
    text = "Do what the message asks."

    #{sandbox}
    """
  end

  @doc "Writes the checks into the workdir, and returns the command that runs them."
  def write_probe!(workdir, name, checks) do
    File.mkdir_p!(workdir)

    lines =
      for {check, command} <- checks do
        "( #{command} ) > #{name}.#{check} 2>&1; echo \"#{check}=$?\" >> #{name}.partial\n"
      end

    File.write!(
      Path.join(workdir, "#{name}.sh"),
      "cd '#{workdir}' && rm -f #{name}.partial\n#{lines}mv #{name}.partial #{name}.results\n"
    )

    "sh '#{Path.join(workdir, name <> ".sh")}'"
  end

  @doc "`%{check => {passed?, output}}`, or nil while the probe has not finished."
  def results(workdir, name) do
    case File.read(Path.join(workdir, "#{name}.results")) do
      {:ok, text} ->
        for line <- String.split(text, "\n", trim: true), into: %{} do
          [check, status] = String.split(line, "=")
          {check, {status == "0", File.read!(Path.join(workdir, "#{name}.#{check}"))}}
        end

      {:error, :enoent} ->
        nil
    end
  end

  @doc "The names of the checks that passed, sorted."
  def passed(results), do: for({check, {true, _output}} <- results, do: check) |> Enum.sort()
end
