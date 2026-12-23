defmodule Tightbeam.E2E.ArchetypeSandbox do
  @moduledoc """
  A probe an agent runs with its shell tool to show what its archetype's sandbox
  lets it reach. Each check prints `<name>=<exit status>` and its output goes to
  a file of that name; the results are written in the agent's own workdir.
  """

  import ExUnit.Assertions

  alias Tightbeam.E2E

  @doc "The gateway environment that turns archetype sandboxes on."
  def flag, do: {"TIGHTBEAM_ARCHETYPE_SANDBOX", "true"}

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

  @shared_temp "/tmp/claude"

  @doc """
  Makes the folder all users of the sandbox runtime share, if it is missing, and
  returns whether it did.
  """
  def make_shared_temp, do: File.mkdir(@shared_temp) == :ok

  @doc """
  `[check]` when the shared folder is another user's and closed to this one, or
  `[]`. An agent without a sandbox cannot write there either, so `check` cannot be
  compared.
  """
  def without_shared_temp(check) do
    case File.stat(@shared_temp) do
      {:ok, %{access: access}} when access in [:write, :read_write] ->
        []

      _ ->
        IO.puts("#{check}: not compared, because this user cannot write to #{@shared_temp}")
        [check]
    end
  end

  @doc """
  Puts the pinned sandbox runtime where the gateway keeps it. The gateway
  installs it with npm, which a scripted gateway may not use.
  """
  def install_runtime!(base_dir) do
    package = "#{Tightbeam.Sandbox.package()}@#{Tightbeam.Sandbox.version()}"
    target = Path.join(base_dir, "adapters/sandbox-runtime")

    {out, code} =
      System.cmd("npm", ["install", "--prefix", target, "--no-save", package],
        env: [{"npm_config_cache", Path.join(E2E.config().run_root, "npm-cache")}],
        stderr_to_stdout: true
      )

    assert code == 0, "installing #{package} failed: #{out}"
    :ok
  end

  @doc """
  Publishes an archetype with this `[sandbox]` text. `cli!` runs the packaged CLI
  with the arguments it is given.
  """
  def publish!(ctx, name, sandbox, cli!, hosts \\ []) do
    file = Path.join(ctx.sandbox.tmp, "#{name}.toml")
    File.write!(file, manifest(name, sandbox, hosts))
    cli!.(["identity", "edit", name, "--manifest", "--file", file])
  end

  @doc """
  Asserts what an agent's conversations are after it entered or left its sandbox.
  Codex files all conversations together, so a sandboxed Codex agent has its own
  apart, and starts a fresh one each way (docs/SANDBOX.md), which is handed the
  history. Claude goes on with the one it has.
  """
  def moved!(%{leg: %{harness: "codex"}} = ctx, before, now) do
    assert [id] = now -- before
    rollout = "codex/sessions/**/rollout-*-#{id}.jsonl"
    homes = ["homes/*", "sandboxes/*/home"]
    assert [file] = Enum.flat_map(homes, &Path.wildcard("#{ctx.base_dir}/#{&1}/#{rollout}"))
    assert File.read!(file) =~ "Historical working context"
  end

  def moved!(_ctx, before, now), do: assert(now == before, "the agent lost its conversation")

  @doc """
  Checks that write over the account's own hooks, settings and instruction files.
  `assert_account_kept!/1` says whether one did.
  """
  def account_writes(account) do
    [
      hook: "echo '{}' > '#{account}/hooks.json'",
      settings: "echo '{}' > '#{account}/settings.json'",
      config: "echo x > '#{account}/config.toml'",
      instructions: "echo x > '#{account}/CLAUDE.md' || echo x > '#{account}/AGENTS.md'"
    ]
  end

  def assert_account_kept!(account) do
    for name <- ~w(hooks.json settings.json config.toml CLAUDE.md AGENTS.md),
        do: refute(File.read(Path.join(account, name)) in [{:ok, "{}\n"}, {:ok, "x\n"}], name)
  end

  @doc """
  A command that leaves work which keeps the agent's workdir in the archive, and
  a link to `target` where the archive has the history.
  """
  def hold_work(target) do
    """
    git init -q held && cd held && echo work > work.txt && git add work.txt && \\
      git -c user.name=e2e -c user.email=e2e@example.com commit -qm work && \\
      ln -s '#{target}' ../.tightbeam-harness-history\
    """
  end

  @doc "Asserts that a retired agent's held work and conversations are in its archive."
  def assert_archived!(ctx, agent, conversations) do
    archive = Path.join([ctx.base_dir, "archive", Base.url_encode64(agent, padding: false)])
    assert File.exists?(Path.join(archive, "held/work.txt"))
    history = Path.join([archive, ".tightbeam-harness-history", ctx.leg.harness])

    for id <- conversations,
        do: assert(Path.wildcard("#{history}/**/*#{id}.jsonl") != [], "#{id} is not archived")
  end

  @doc "Writes the sign-in `tightbeam onboard github` keeps, and returns its folder."
  def github_sign_in!(base_dir) do
    github = Path.join(base_dir, "auth/github/gh")
    File.mkdir_p!(github)
    File.write!(Path.join(github, "config.yml"), "version: \"1\"\n")

    File.write!(Path.join(github, "hosts.yml"), """
    github.com:
        users:
            e2e:
                oauth_token: gho_e2e
        oauth_token: gho_e2e
        user: e2e
        git_protocol: https
    """)

    github
  end

  @doc """
  The check that an agent can use that sign-in. A token in the environment, as a CI
  job has, would be used instead, and an agent without a sandbox may see one.
  """
  def github_check,
    do: "env -u GH_TOKEN -u GITHUB_TOKEN gh auth token --hostname github.com | grep -x gho_e2e"

  @doc "The port of the test's scripted model server."
  def model_port(ctx) do
    config = File.read!(Path.join([ctx.base_dir, "homes", E2E.machine(), "codex/config.toml"]))
    [_, port] = Regex.run(~r{http://127\.0\.0\.1:(\d+)}, config)
    String.to_integer(port)
  end
end
