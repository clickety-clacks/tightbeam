defmodule Tightbeam.E2E.Scripted do
  @moduledoc """
  The scripted model source (see `Tightbeam.E2E.ModelSource`).

  A scripted leg runs the real harness CLIs and the real ACP adapters, but
  their model requests go to `e2e/fake_model/fake_model.py` instead of a
  provider.

  The gateway's own catalog, onboarding and credential checks call provider
  URLs too. With a placeholder key a real provider would reject them and
  Tightbeam would record a permanent credential incident that refuses every
  turn, so those calls must never reach a provider. Two routes keep them off:

  - **Provider URL setting.** When the package lists `test-provider-base-urls-v1`
    in `GET /version`, the gateway gets `TIGHTBEAM_TEST_PROVIDER_BASE_URLS`
    pointing every provider at the fake, so its catalog loads from the fake
    (two models per provider) and harness CLIs get their base URLs from
    Tightbeam. On Linux the gateway still runs in the network sandbox below,
    so outside attempts stay impossible and recorded; elsewhere (macOS) it runs
    next to the fake under `e2e/sandbox/with-fake.sh`, unsealed.
  - **Network sandbox only** (older packages, Linux only). The gateway runs
    under `e2e/sandbox/loopback-ns.sh`, a loopback-only network namespace from
    first boot, so its provider calls fail as network errors, which it treats
    as advisory. Its catalog stays empty.

  On a platform without namespaces and a package without the setting,
  `prepare/1` returns `{:not_run, ...}`.

  ## Scripting replies

  Every sandbox starts with `e2e/fake_model/journeys.json`: the replies the
  client_e2e journeys need (a `uname -s` tool call, slow turns to cancel,
  interrupt or overlap, the exact words they ask for), and "OK" otherwise.
  A test may replace it with `script!/2` (format in
  `e2e/fake_model/fake_model.py`). The server reads the file on every
  request, so the script can change during a test. The codex adapter's
  wiring probe is always answered.
  """

  alias Tightbeam.E2E

  # Each sandbox has its own network namespace, so the same port is free in
  # every one of them.
  @fake_port 18_080
  @key_env "FAKE_MODEL_API_KEY"
  @provider_urls_feature "test-provider-base-urls-v1"

  # Model ids the fake lists, so the catalog has a second model to switch to.
  # Codex keeps only ids its own engine also knows, so its pair is built in.
  @catalog %{
    "anthropic" => ["claude-haiku-5-5", "claude-sonnet-5-5"],
    "openai" => ["gpt-5.6-luna", "gpt-5.6-terra"]
  }

  @doc """
  Builds the run's template base once. `{:ok, run}`; `{:not_run, reason}`
  only when this platform cannot host scripted legs (no namespaces and no
  provider URL setting in the package); otherwise `{:error, reason}` (a
  missing tool, namespaces unavailable on Linux, or the template failing to
  build), which fails the run.
  """
  def prepare(opts) do
    netns? = match?({:unix, :linux}, :os.type())

    with :ok <- tools(netns?),
         :ok <- if(netns?, do: namespaces(), else: :ok) do
      root = Path.join(opts.run_root, "scripted")
      File.mkdir_p!(root)
      # Codex rejects reasoning-effort settings for a model id missing from its
      # built-in list, so the scripted codex model is the leg's real model.
      codex_model =
        Enum.find_value(Tightbeam.E2E.Harnesses.resolve(), &(&1.name == "codex" && &1.model))

      {out, code} =
        System.cmd(
          "bash",
          [
            script("sandbox/template-base.sh"),
            "--package",
            opts.package_dir,
            "--host",
            opts.machine,
            "--out",
            root,
            "--port",
            Integer.to_string(free_port())
          ],
          env: [
            {"npm_config_cache", opts.npm_cache},
            {"FAKE_MODEL_PORT", Integer.to_string(@fake_port)},
            {"FAKE_CODEX_MODEL", codex_model}
          ],
          stderr_to_stdout: true
        )

      File.write!(Path.join(root, "template-base.log"), out)

      provider_urls? = code == 0 and provider_urls?(root)

      cond do
        code != 0 ->
          {:error,
           "the scripted template base could not be prepared (exit #{code}): " <>
             String.slice(out, -800, 800)}

        netns? or provider_urls? ->
          {:ok,
           %{
             template: Path.join(root, "base"),
             root: root,
             netns: netns?,
             provider_urls: provider_urls?,
             models: catalog(opts)
           }}

        true ->
          {:not_run,
           "needs network sandbox (Linux only) or a package that supports " <>
             "TIGHTBEAM_TEST_PROVIDER_BASE_URLS"}
      end
    end
  end

  @doc """
  Prepares one sandbox: copies the template into `opts.base` and returns the
  gateway environment, the argv prefix the gateway boots under
  (`loopback-ns.sh`, or `with-fake.sh` without namespaces), and the log paths
  kept as evidence.
  """
  def start(run, opts) do
    dir = Path.join(opts.dir, "scripted")
    File.mkdir_p!(dir)
    copy_template!(run.template, opts.base)
    # In a namespace every sandbox can use the same port; otherwise each fake
    # needs its own, and codex's config.toml must name it.
    port = if run.netns, do: @fake_port, else: free_port()
    if port != @fake_port, do: point_codex_at!(opts.base, port)
    fake = "http://127.0.0.1:#{port}"

    handle = %{
      dir: dir,
      kept: Path.join([run.root, "egress", opts.test <> ".jsonl"]),
      script: Path.join(dir, "model-script.json"),
      requests: Path.join(dir, "requests.jsonl"),
      egress: Path.join(dir, "egress.jsonl")
    }

    File.cp!(script("fake_model/journeys.json"), handle.script)

    base_url =
      if run.provider_urls,
        do:
          {"TIGHTBEAM_TEST_PROVIDER_BASE_URLS", "anthropic=#{fake},openai=#{fake},gemini=#{fake}"},
        else: {"ANTHROPIC_BASE_URL", fake}

    env = [
      base_url,
      {"CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC", "1"},
      {@key_env, "placeholder"},
      # The fake's model list when a test's script names none.
      {"FAKE_MODEL_MODELS", JSON.encode!(run.models)},
      # The template already holds the adapters; nothing may install inside.
      {"npm_config_offline", "true"}
    ]

    fake_args = [
      "--fake-port",
      Integer.to_string(port),
      "--fake-script",
      handle.script,
      "--fake-log",
      handle.requests,
      "--"
    ]

    {wrap, logs} =
      if run.netns do
        {[
           "bash",
           script("sandbox/loopback-ns.sh"),
           "--dir",
           dir,
           "--expose",
           Integer.to_string(opts.port) | fake_args
         ],
         [
           handle.requests,
           handle.egress,
           Path.join(dir, "fake_model.out"),
           Path.join(dir, "egress.out"),
           Path.join(dir, "relay-outside.out"),
           Path.join(dir, "relay-inside.out")
         ]}
      else
        {["bash", script("sandbox/with-fake.sh"), "--dir", dir | fake_args],
         [handle.requests, Path.join(dir, "fake_model.out")]}
      end

    {:ok, handle, %{env: env, wrap: wrap, logs: logs}}
  end

  @doc """
  Keeps the sandbox's recorded outside attempts for `egress/1` (the test's
  directory may be removed afterwards). The sandbox's helpers exit with its
  gateway.
  """
  def stop(handle) do
    keep_attempts(handle)
    :ok
  end

  @doc """
  Environment for a real leg. Claude: points the CLI at a pass-through
  recorder (`e2e/fake_model/recorder.py`) in front of the real provider, so
  the turn stays real and its exchanges are kept for `drift/1`. The gateway's
  own catalog and credential checks still go straight to the provider. The
  recorder is linked to the calling test process and exits with it.

  Codex: nothing. The real codex leg runs exactly as production does; its
  shapes are recorded by one extra codex turn in `drift/1` instead.
  """
  def real_leg_env(run, %{dir: dir, harness: "claude"} = opts) do
    out = Path.join([run.root, "recordings", Map.get(opts, :test, Path.basename(dir))])

    case recorder("https://api.anthropic.com", out) do
      {:ok, _recorder, port} -> {:ok, [{"ANTHROPIC_BASE_URL", "http://127.0.0.1:#{port}"}]}
      error -> error
    end
  end

  def real_leg_env(_run, _opts), do: {:ok, []}

  @doc """
  Shape drift between the real legs' recorded exchanges and the scripted
  server's replies to the same requests (`e2e/fake_model/shape.py`), or nil
  when no real leg was recorded. When a real codex leg ran, one extra codex
  turn is recorded first (see `record_codex_turn/1`). The exchanges and the
  full comparison are copied to `OUT/recorded-exchanges/` so the scripts can
  be refreshed from them. Drift never fails the run.
  """
  def drift(run) do
    codex = if codex_real_leg_ran?(), do: record_codex_turn(run), else: %{}
    recordings = Path.join(run.root, "recordings")
    dirs = Path.wildcard(Path.join(recordings, "*"))

    cond do
      dirs != [] -> Map.merge(compare(recordings, dirs), codex)
      codex != %{} -> codex
      true -> nil
    end
  end

  defp compare(recordings, dirs) do
    evidence = Path.join(E2E.config().out_dir, "recorded-exchanges")
    File.mkdir_p!(evidence)
    {_, 0} = System.cmd("cp", ["-a", recordings <> "/.", evidence])
    details = Path.join(evidence, "drift.json")

    args =
      ["-I", script("fake_model/shape.py"), "--out", details] ++
        Enum.flat_map(dirs, &["--recordings", &1])

    case System.cmd("python3", args, stderr_to_stdout: true) do
      {out, 0} ->
        out
        |> String.split("\n", trim: true)
        |> List.last()
        |> JSON.decode!()
        |> Map.put("details", "recorded-exchanges/drift.json")

      {out, code} ->
        %{"error" => "shape comparison failed (exit #{code}): #{String.slice(out, -500, 500)}"}
    end
  end

  defp codex_real_leg_ran? do
    Enum.any?(
      E2E.config().legs,
      &(&1.harness == "codex" and &1.source == "real" and &1.status == :run)
    )
  end

  # One extra real codex turn, recorded. Codex's default transport is a
  # websocket that ignores base-URL variables, so this turn runs the
  # adapters' codex through a custom provider pointed at the recorder, with
  # the test credential (`requires_openai_auth`) and websockets off. Its
  # shapes therefore come from codex's HTTP-streaming transport. The scratch
  # CODEX_HOME holding the credential copy is removed afterwards; recordings
  # keep header names only.
  defp record_codex_turn(run) do
    note = %{
      "codex_transport" =>
        "codex shapes come from one extra codex turn over its HTTP-streaming transport " <>
          "(custom provider); the real codex leg itself is not recorded"
    }

    h = Enum.find(Tightbeam.E2E.Harnesses.resolve(), &(&1.name == "codex"))
    work = Path.join(run.root, "codex-recorded-turn")

    try do
      case codex_turn(run, h, work) do
        :ok -> note
        {:error, why} -> Map.put(note, "codex_recording_error", why)
      end
    after
      File.rm_rf(work)
    end
  end

  defp codex_turn(run, h, work) do
    {kind, upstream, path} =
      case File.read(Path.join(h.keys_dir, "kind")) do
        {:ok, "api_key" <> _} -> {"api_key", "https://api.openai.com", "/v1"}
        _ -> {"subscription", "https://chatgpt.com", "/backend-api/codex"}
      end

    codex_home = Path.join(work, "codex-home")
    for dir <- ~w(codex-home home tmp cwd), do: File.mkdir_p!(Path.join(work, dir))
    File.cp!(Path.join(h.keys_dir, "auth.json"), Path.join(codex_home, "auth.json"))
    File.chmod!(Path.join(codex_home, "auth.json"), 0o600)
    out = Path.join([run.root, "recordings", "codex-recorded-turn"])

    with {:ok, recorder, port} <- recorder(upstream, out) do
      File.write!(Path.join(codex_home, "config.toml"), """
      model = "#{h.model}"
      model_provider = "e2e-recorder"
      check_for_update_on_startup = false

      [analytics]
      enabled = false

      [feedback]
      enabled = false

      [features]
      plugins = false
      apps = false

      [model_providers.e2e-recorder]
      name = "e2e-recorder"
      base_url = "http://127.0.0.1:#{port}#{path}"
      wire_api = "responses"
      requires_openai_auth = true
      supports_websockets = false
      """)

      codex = Path.join(run.template, "adapters/node_modules/.bin/codex")

      args = [
        "exec",
        "--skip-git-repo-check",
        "Run the shell command `echo recorded-codex-turn` and reply with its output."
      ]

      env = [
        {"CODEX_HOME", codex_home},
        {"HOME", Path.join(work, "home")},
        {"TMPDIR", Path.join(work, "tmp")},
        {"OPENAI_API_KEY", nil}
      ]

      # codex exec reads more prompt from stdin unless it is closed.
      result =
        System.cmd(
          "sh",
          ["-c", ~s(exec "$@" < /dev/null), "codex-turn", codex | args],
          env: env,
          cd: Path.join(work, "cwd"),
          stderr_to_stdout: true
        )

      Port.close(recorder)
      # A ChatGPT sign-in's refresh token is single-use; keep the refreshed one.
      Tightbeam.E2E.Harnesses.write_back_credential(
        %{h | kind: kind},
        Path.join(codex_home, "auth.json")
      )

      case result do
        {_, 0} -> :ok
        {out, code} -> {:error, "codex exited #{code}: #{String.slice(out, -300, 300)}"}
      end
    end
  end

  # Starts the pass-through recorder; it exits when its port closes.
  defp recorder(upstream, out) do
    port = free_port()

    recorder =
      Port.open({:spawn_executable, System.find_executable("python3")}, [
        :binary,
        {:line, 4096},
        args: [
          "-I",
          script("fake_model/recorder.py"),
          "--port",
          Integer.to_string(port),
          "--upstream",
          upstream,
          "--out",
          out
        ]
      ])

    receive do
      {^recorder, {:data, {:eol, "recorder: ready"}}} -> {:ok, recorder, port}
    after
      10_000 -> {:error, :recorder_not_ready}
    end
  end

  @doc "Writes the reply script for a sandbox (a map, encoded as JSON)."
  def script!(%{script: path}, script) when is_map(script) do
    File.write!(path <> ".tmp", JSON.encode!(script))
    File.rename!(path <> ".tmp", path)
  end

  @doc "The requests the fake model server received, oldest first."
  def requests(%{requests: path}), do: read_jsonl(path)

  @doc """
  Every outside connection attempt the run's scripted sandboxes made, all
  blocked: `%{"never_fails" => true, "hosts" => %{host => count},
  "tests" => %{test => [%{"host", "via", "process", "count"}]}}`, or nil when
  there were none. `process` is the program that owned the socket, or nil
  when it could not be found.
  """
  def egress(nil), do: nil

  def egress(run) do
    tests =
      for path <- Path.wildcard(Path.join([run.root, "egress", "*.jsonl"])),
          attempts = read_jsonl(path),
          attempts != [],
          into: %{} do
        rows =
          attempts
          |> Enum.frequencies_by(&{host(&1), &1["via"], &1["process"]})
          |> Enum.map(fn {{host, via, process}, n} ->
            %{"host" => host, "via" => via, "process" => process, "count" => n}
          end)
          |> Enum.sort_by(&{&1["host"], &1["via"]})

        {Path.basename(path, ".jsonl"), rows}
      end

    if tests == %{} do
      nil
    else
      hosts =
        tests
        |> Map.values()
        |> List.flatten()
        |> Enum.reduce(%{}, fn row, acc ->
          Map.update(acc, row["host"], row["count"], &(&1 + row["count"]))
        end)

      %{"never_fails" => true, "hosts" => hosts, "tests" => tests}
    end
  end

  defp keep_attempts(%{egress: egress, kept: kept}) do
    File.mkdir_p!(Path.dirname(kept))

    case File.read(egress) do
      {:ok, text} -> File.write!(kept, text)
      {:error, :enoent} -> :ok
    end
  end

  @doc """
  True when the gateway's latest boot summary in `log_path` is NOT READY and
  names exactly one gap for `leg` ("claude on host"): model discovery failed
  because the sandbox blocked the network. The gateway itself says a named
  request can still reach the harness then. Any other gap is a real failure.
  """
  def only_catalog_blocked?(log_path, leg) do
    lines =
      log_path
      |> File.read!()
      |> String.split("\n")
      |> Enum.map(&String.replace(&1, ~r/^\d\d:\d\d:\d\d\.\d+ \[\w+\] ?/, ""))
      |> Enum.reject(&(String.trim(&1) == ""))

    summary =
      lines
      |> Enum.reverse()
      |> Enum.take_while(&(not String.starts_with?(&1, "NOT READY: ")))
      |> Enum.reverse()

    rows =
      summary
      |> Enum.drop_while(&(String.trim_trailing(&1) != "  " <> leg <> ":"))
      |> Enum.drop(1)
      |> Enum.take_while(&String.starts_with?(&1, "    "))

    prefix = "    Model discovery for #{leg} did not confirm readiness ("

    rows != [] and
      Enum.all?(rows, fn row ->
        String.starts_with?(row, prefix) and
          (String.contains?(row, "({:network, {:failed_connect,") or
             String.contains?(row, "({:probe_failed, 7,") or
             String.contains?(row, "({:probe_failed, 6,"))
      end)
  end

  @doc "Every recorded outside attempt: `%{\"via\" => \"dns\" | \"proxy\", \"host\" => ...}`."
  def attempts(%{egress: path}), do: read_jsonl(path)

  defp host(%{"host" => host}), do: host |> String.split(":") |> hd() |> String.trim_trailing(".")

  defp read_jsonl(path) do
    case File.read(path) do
      {:ok, text} ->
        text |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)

      {:error, :enoent} ->
        []
    end
  end

  defp tools(netns?) do
    needed = if netns?, do: ~w(bash unshare ip python3 curl), else: ~w(bash python3 curl)

    case Enum.reject(needed, &System.find_executable/1) do
      [] ->
        :ok

      missing ->
        {:error, "the scripted model source needs #{Enum.join(missing, ", ")} on PATH"}
    end
  end

  # Whether the package's GET /version (kept by template-base.sh) lists the
  # provider URL setting.
  defp provider_urls?(root) do
    case File.read(Path.join(root, "version.json")) do
      {:ok, text} ->
        case JSON.decode(text) do
          {:ok, %{"features" => features}} when is_list(features) ->
            @provider_urls_feature in features

          _ ->
            false
        end

      {:error, _} ->
        false
    end
  end

  # Two models per provider: each leg's own model first, then the next of
  # @catalog that differs.
  defp catalog(_opts) do
    legs = Map.new(Tightbeam.E2E.Harnesses.resolve(), &{&1.name, &1.model})

    for {api, harness} <- [{"anthropic", "claude"}, {"openai", "codex"}], into: %{} do
      {api, Enum.take(Enum.uniq(Enum.reject([legs[harness] | @catalog[api]], &is_nil/1)), 2)}
    end
  end

  defp point_codex_at!(base, port) do
    for config <- Path.wildcard(Path.join(base, "homes/*/codex/config.toml")) do
      text = File.read!(config)
      File.write!(config, String.replace(text, "127.0.0.1:#{@fake_port}", "127.0.0.1:#{port}"))
    end
  end

  defp namespaces do
    case System.cmd("unshare", ["--user", "--map-root-user", "--net", "--mount", "true"],
           stderr_to_stdout: true
         ) do
      {_, 0} ->
        :ok

      {out, _} ->
        {:error, "the network sandbox needs unprivileged namespaces: #{String.trim(out)}"}
    end
  end

  # The installed adapters are most of the template (hundreds of MB) and are
  # only read, so each sandbox hard-links them; the small credential and
  # config homes, which the gateway writes, are copied.
  defp copy_template!(template, base) do
    File.mkdir_p!(base)

    for entry <- File.ls!(template) do
      args = if entry == "adapters", do: ["-al"], else: ["-a"]

      case System.cmd("cp", args ++ [Path.join(template, entry), base], stderr_to_stdout: true) do
        {_, 0} ->
          :ok

        {out, code} ->
          raise "copying the scripted template's #{entry} failed (exit #{code}): #{out}"
      end
    end
  end

  defp script(rel), do: Path.expand(Path.join("..", rel), __DIR__)

  defp free_port do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    port
  end
end
