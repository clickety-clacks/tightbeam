defmodule Tightbeam.E2E.Harklight do
  @moduledoc """
  The `harklight` area: runs the Harklight compatibility harness in
  `compat/harklight/` against the package under test, a real published
  Harklight Server and the `harklight-agent` bundled in that package (the
  Agent under test), and turns each of its operations into one result row.

  `compat/harklight/` is used as it is, through its own `run.sh`, never
  copied. Its session is answered by a local fake model on Tightbeam's
  local-model provider; that is the only stand-in, and the property checked
  (the Harklight path between gateway, Agent and Server) lives outside it.

  The Server is the published Harklight Server release marked latest,
  fetched and checked against its `SHA256SUMS` by `compat/harklight`. When
  that release ships Harklight's shared e2e stack fixture
  (`fixtures/e2e-stack/stack`) and the harness takes `--stack-fixture`, the
  harness brings the Server up with that fixture; otherwise with its own
  bring-up. The result says which.

  The run's `harklight` block in `e2e-result.json` (see `describe/0`) names
  the Server tag and tarball sha256, the bundled Agent's version and sha256,
  and the Chat window the run used.
  """

  alias Tightbeam.E2E
  alias Tightbeam.E2E.Recorder

  @key {__MODULE__, :prepared}
  @stands_in "language model: a local fake on Tightbeam's local-model provider"

  @doc """
  Runs one compatibility-harness invocation named `name` (`compat` for the
  compatibility set, or a long scenario's name, passed as `--scenario`) and
  records one row per operation. Returns the recorded rows.
  """
  def run(name) do
    started = System.monotonic_time(:millisecond)

    rows =
      try do
        case prepare() do
          {:ok, inputs} -> invoke(name, inputs, started)
          {:not_run, reason} -> [whole_row(name, "not_run", reason, started)]
          {:not_applicable, reason} -> [whole_row(name, "not_applicable", reason, started)]
        end
      rescue
        error ->
          [
            whole_row(
              name,
              "fail",
              "#{inspect(error.__struct__)}: #{Exception.message(error)}",
              started
            )
          ]
      end

    Enum.each(rows, &Recorder.record/1)
    rows
  end

  @doc "Fails the calling test when any of `rows` failed."
  def assert_passed(rows) do
    bad = Enum.filter(rows, &(&1.status == "fail"))
    ExUnit.Assertions.assert(bad == [], Enum.map_join(bad, "\n", &"#{&1.name}: #{&1.reason}"))
  end

  @doc "The run's `harklight` result block; nil when the area did not run."
  def describe do
    case :persistent_term.get(@key, nil) do
      {:ok, inputs} ->
        %{
          server: %{
            tag: inputs.server_tag,
            version: inputs.server_version,
            file: Path.basename(inputs.server_tarball),
            sha256: inputs.server_sha256,
            bring_up:
              if(inputs.stack_fixture,
                do:
                  "Harklight e2e stack fixture (fixtures/e2e-stack/stack from the same release)",
                else:
                  "compat/harklight's own bring-up (the release ships no stack fixture, or this checkout's harness has no --stack-fixture)"
              )
          },
          agent: %{
            source: "bundled in the package under test (libexec/harklight-agent)",
            version: inputs.agent_version,
            sha256: inputs.agent_sha256
          },
          chat_window: %{
            mode: "real",
            note:
              "the Server runs with its own Chat window: the long scenarios take no window parameter yet, so no shorter window is set and they wait the real one"
          }
        }

      {status, reason} when status in [:not_run, :not_applicable] ->
        %{status: Atom.to_string(status), reason: reason}

      nil ->
        nil
    end
  end

  # ---- inputs, fetched once per run

  defp prepare do
    case :persistent_term.get(@key, nil) do
      nil ->
        :global.trans({@key, self()}, fn ->
          case :persistent_term.get(@key, nil) do
            nil ->
              result = fetch_inputs()
              :persistent_term.put(@key, result)
              result

            result ->
              result
          end
        end)

      result ->
        result
    end
  end

  defp fetch_inputs do
    config = E2E.config()
    package = config.package
    agent = Path.join(package.dir, "libexec/harklight-agent")

    cond do
      not File.regular?(Path.join(repo_root(), "compat/harklight/run.sh")) ->
        {:not_run, "this checkout has no compat/harklight harness"}

      # The Harklight Server and Agent releases are Linux x86_64. On another
      # platform the area does not apply; its rows say so explicitly.
      package.platform != "linux-x86_64" ->
        {:not_applicable,
         "the Harklight compatibility harness runs on Linux x86_64 only (this host: #{package.platform})"}

      not File.regular?(agent) ->
        {:not_run,
         "the package bundles no Harklight Agent (libexec/harklight-agent); the Agent under test is the bundled one"}

      true ->
        dir = Path.join(config.run_root, "harklight-inputs")
        File.mkdir_p!(dir)
        server = fetch_server!(Path.join(dir, "server"))
        legacy = Path.join(dir, "legacy")
        sh!(["compat/harklight/fetch.sh", "--legacy", legacy], "fetch the legacy releases")

        {:ok,
         %{
           server_tarball: server["file"],
           server_tag: server["tag"],
           server_version: server["version"],
           server_sha256: sha256(server["file"]),
           legacy_dir: legacy,
           stack_fixture: stack_fixture(server["file"], Path.join(dir, "fixture")),
           pi_prefix: pi_prefix(Path.join(dir, "pi")),
           agent: agent,
           agent_sha256: sha256(agent),
           agent_version: agent_version(agent)
         }}
    end
  end

  # compat/harklight/fetch.sh takes the release marked latest and checks the
  # tarball against that release's SHA256SUMS.
  defp fetch_server!(dir) do
    sh!(
      ["compat/harklight/fetch.sh", "--server", "latest", dir],
      "fetch the latest Harklight Server release"
    )

    case Path.wildcard(Path.join(dir, "harklight-server-*-linux-x86_64.tar.gz")) do
      [file] ->
        version =
          file
          |> Path.basename()
          |> String.replace_prefix("harklight-server-", "")
          |> String.replace_suffix("-linux-x86_64.tar.gz", "")

        %{"file" => file, "tag" => "v" <> version, "version" => version}

      other ->
        raise "expected one Harklight Server tarball, found #{length(other)}"
    end
  end

  # Harklight's shared e2e stack fixture, taken from the same Server release,
  # when that release ships it and this checkout's harness can use it.
  defp stack_fixture(server_tarball, dir) do
    File.mkdir_p!(dir)

    System.cmd(
      "tar",
      ["-xzf", server_tarball, "-C", dir, "--wildcards", "*/fixtures/e2e-stack/*"],
      stderr_to_stdout: true
    )

    case Path.wildcard(Path.join(dir, "*/fixtures/e2e-stack/stack")) do
      [stack] -> if String.contains?(harness_help(), "--stack-fixture"), do: stack
      _ -> nil
    end
  end

  # The pi CLI every scenario's gateway runs, installed once per run and run
  # once before any gateway starts. Each scenario installing its own while the
  # others boot left a cold pi that could miss the gateway's two-second startup
  # probe ("pi: exec failed: timed out after 2000ms"). The package is the one
  # the harness itself would install.
  defp pi_prefix(dir) do
    with true <- String.contains?(harness_help(), "--pi-prefix"),
         [_, package] <-
           Regex.run(
             ~r/^PI_PACKAGE = "([^"]+)"/m,
             File.read!(Path.join(repo_root(), "compat/harklight/harness.py"))
           ) do
      home = Path.join(dir, "home")
      File.mkdir_p!(home)

      case System.cmd("npm", ["install", "--prefix", dir, package],
             env: [{"HOME", home}],
             stderr_to_stdout: true
           ) do
        {_, 0} ->
          :ok

        {out, code} ->
          raise "could not install #{package} (exit #{code}): #{String.slice(out, -800, 800)}"
      end

      pi = Path.join(dir, "node_modules/.bin/pi")

      case System.cmd(pi, ["--version"], env: [{"HOME", home}], stderr_to_stdout: true) do
        {_, 0} ->
          dir

        {out, code} ->
          raise "the installed pi CLI did not run (exit #{code}): #{String.trim(out)}"
      end
    else
      _ -> nil
    end
  end

  defp agent_version(agent) do
    case System.cmd(agent, ["--version"], stderr_to_stdout: true) do
      {out, 0} -> out |> String.split() |> List.last()
      {out, _} -> "unknown (#{String.trim(out)})"
    end
  end

  # ---- one harness invocation

  defp invoke(name, inputs, started) do
    config = E2E.config()
    repo = repo_root()
    work = Path.join(config.run_root, "harklight-#{name}")
    out = Path.join(work, "out")
    File.mkdir_p!(work)

    help = harness_help()

    cond do
      not String.contains?(help, "--sender-prefix") ->
        [
          whole_row(
            name,
            "not_run",
            "this checkout's compat/harklight harness has no --sender-prefix; e2e senders must be under app:tightbeam-e2e/",
            started
          )
        ]

      name != "compat" and
          name not in scenarios(help) ->
        [
          whole_row(
            name,
            "not_run",
            "this checkout's compat/harklight harness has no scenario #{name}",
            started
          )
        ]

      too_old = agent_too_old(name, inputs.agent_version) ->
        [whole_row(name, "not_applicable", too_old, started)]

      true ->
        run_harness(name, inputs, started, config, repo, work, out)
    end
  end

  # Scenarios that test an Agent feature newer than some packages bundle.
  # Until a package bundles that Agent, the feature is not in what Tightbeam
  # ships, so the scenario does not apply to it; from then on it runs and
  # counts.
  # Browser setup and harklight-connect on a self-hosted Server need 0.2.30
  # (setup-naming's own floor is 0.2.28).
  @scenario_min_agent %{
    "shared-feed" => "0.2.22",
    "direct-sends" => "0.2.39",
    "setup-naming" => "0.2.28",
    "accounts" => "0.2.30",
    "decision-relay" => "0.2.30"
  }

  defp agent_too_old(name, agent_version) do
    with min when is_binary(min) <- @scenario_min_agent[name],
         {:ok, have} <- Version.parse(agent_version || ""),
         :lt <- Version.compare(have, min) do
      "needs bundled Agent >= #{min}, package has #{agent_version}"
    else
      _ -> nil
    end
  end

  defp run_harness(name, inputs, started, config, repo, work, out) do
    args =
      [
        "--tightbeam-package",
        config.package.tarball,
        "--agent-binary",
        inputs.agent,
        "--server-tarball",
        inputs.server_tarball,
        "--out",
        out,
        # Every e2e sender id is under app:tightbeam-e2e/<run-id>/.
        "--sender-prefix",
        "app:tightbeam-e2e/#{Path.basename(config.run_root)}/"
      ] ++
        if(name == "compat",
          # Only the compatibility set makes protocol-0.1 messages.
          do: ["--legacy-dir", inputs.legacy_dir],
          else: ["--scenario", name]
        ) ++
        if(inputs.stack_fixture, do: ["--stack-fixture", inputs.stack_fixture], else: []) ++
        if(inputs[:pi_prefix], do: ["--pi-prefix", inputs.pi_prefix], else: []) ++
        if(name == "direct-sends",
          do: ["--baseline-agent-binary", other_agent(inputs.agent_version, work)],
          else: []
        )

    log = Path.join(work, "harness.log")

    {_, code} =
      System.cmd(
        "bash",
        ["-c", ~s(exec bash "$0" "$@" >"#{log}" 2>&1), "compat/harklight/run.sh" | args],
        cd: repo,
        env: [{"TMPDIR", work}]
      )

    result_path = Path.join(out, "result.json")

    rows =
      case File.read(result_path) do
        {:ok, text} ->
          case text |> JSON.decode!() |> Map.get("operations", []) do
            [] ->
              [
                whole_row(
                  name,
                  "not_run",
                  "the compatibility harness exited #{code} and its result.json lists no operations",
                  started
                )
              ]

            ops ->
              Enum.map(ops, &op_row(name, &1, started))
          end

        {:error, _} ->
          [
            whole_row(
              name,
              "fail",
              "the compatibility harness exited #{code} and wrote no result.json",
              started
            )
          ]
      end

    rows =
      if code != 0 and Enum.all?(rows, &(&1.status == "pass")),
        do:
          rows ++
            [
              whole_row(
                name,
                "fail",
                "the compatibility harness exited #{code} although every operation passed",
                started
              )
            ],
        else: rows

    if Enum.any?(rows, &(&1.status != "pass")) do
      evidence = keep_evidence(name, work, out, config.out_dir)
      Enum.map(rows, &if(&1.status == "pass", do: &1, else: %{&1 | evidence: evidence}))
    else
      rows
    end
  end

  # direct-sends runs a second Agent beside the bundled one: the other release
  # of the Agent support window (compat/harklight/window.mjs), the current one
  # unless the package bundles it, so the scenario covers both the Agent's keyed
  # wakes and its capture path, and the upgrade from the older to the newer.
  defp other_agent(bundled_version, work) do
    versions =
      case System.cmd("node", ["compat/harklight/window.mjs", "harklight-agent"], cd: repo_root()) do
        {out, 0} ->
          out |> JSON.decode!() |> Enum.map(& &1["version"])

        {out, code} ->
          raise "could not read the Harklight Agent support window (exit #{code}): #{out}"
      end

    version = versions |> Enum.reverse() |> Enum.find(&(&1 != bundled_version))
    dir = Path.join(work, "other-agent")

    sh!(
      ["compat/harklight/fetch.sh", "--agent", version, dir],
      "fetch Harklight Agent #{version}"
    )

    [tarball] = Path.wildcard(Path.join(dir, "harklight-agent-*.tar.gz"))
    {_, 0} = System.cmd("tar", ["-xzf", tarball, "-C", dir])
    [binary] = Path.wildcard(Path.join(dir, "*/harklight-agent"))
    binary
  end

  # The names `--scenario` accepts, from the harness's argparse usage
  # (`--scenario {a,b}`).
  defp scenarios(help) do
    case Regex.run(~r/--scenario \{([^}]*)\}/, help) do
      [_, names] -> String.split(names, ",")
      nil -> []
    end
  end

  defp harness_help do
    {help, _} =
      System.cmd("python3", ["-I", "compat/harklight/harness.py", "--help"],
        cd: repo_root(),
        stderr_to_stdout: true
      )

    help
  end

  defp op_row(name, op, started) do
    %{
      id: "harklight-#{name}-#{op["name"]}",
      run: name,
      name: "#{name}: #{op["name"]}",
      area: "harklight",
      harness: nil,
      model_source: nil,
      stands_in: @stands_in,
      status: op["status"],
      duration_ms: System.monotonic_time(:millisecond) - started,
      reason: if(op["status"] != "pass", do: op["detail"]),
      evidence: nil
    }
  end

  defp whole_row(name, status, reason, started) do
    %{
      id: "harklight-#{name}",
      run: name,
      name: name,
      area: "harklight",
      harness: nil,
      model_source: nil,
      stands_in: @stands_in,
      status: status,
      duration_ms: System.monotonic_time(:millisecond) - started,
      reason: reason,
      evidence: nil
    }
  end

  # The harness's console log, result.json and logs/ (gateway, Server and
  # Agent-call logs; no credentials are involved).
  defp keep_evidence(name, work, out, out_dir) do
    rel = Path.join("evidence", "harklight-#{name}")
    dest = Path.join(out_dir, rel)
    File.mkdir_p!(dest)
    log = Path.join(work, "harness.log")
    if File.regular?(log), do: File.cp!(log, Path.join(dest, "harness.log"))
    result = Path.join(out, "result.json")
    if File.regular?(result), do: File.cp!(result, Path.join(dest, "result.json"))
    logs = Path.join(out, "logs")
    if File.dir?(logs), do: File.cp_r!(logs, Path.join(dest, "logs"))
    rel
  rescue
    error -> "evidence copy failed: #{Exception.message(error)}"
  end

  # ---- helpers

  defp sh!([script | args], what) do
    case System.cmd("bash", [script | args], cd: repo_root(), stderr_to_stdout: true) do
      {out, 0} -> out
      {out, code} -> raise "could not #{what} (exit #{code}): #{String.slice(out, -800, 800)}"
    end
  end

  defp sha256(path) do
    path
    |> File.stream!(65_536)
    |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end

  defp repo_root, do: Path.expand("../..", __DIR__)
end
