defmodule Tightbeam.E2E.Scripted do
  @moduledoc """
  The scripted model source (see `Tightbeam.E2E.ModelSource`).

  A scripted leg runs the real harness CLIs and the real ACP adapters, but
  their model requests go to `e2e/fake_model/fake_model.py` instead of a
  provider. Each sandbox's gateway runs under `e2e/sandbox/loopback-ns.sh`: a
  loopback-only network namespace from first boot, so nothing inside can reach
  an outside host and every attempt is recorded.

  Why a network sandbox and not just a base URL: the gateway's own catalog,
  onboarding and credential checks call fixed provider URLs. With a placeholder
  key those calls would be rejected and Tightbeam would record a permanent
  credential incident that refuses every turn. In the sandbox they fail as
  network errors instead, which the gateway treats as advisory.

  Linux only. Elsewhere `prepare/1` returns `{:not_run, ...}`.

  ## Scripting replies

  A test writes its reply script with `script!/2` (format in
  `e2e/fake_model/fake_model.py`). The server reads the file on every request,
  so the script can change during a test. Without one, every request gets the
  text reply "OK", and the codex adapter's wiring probe is always answered.
  """

  # Each sandbox has its own network namespace, so the same port is free in
  # every one of them.
  @fake_port 18_080
  @key_env "FAKE_MODEL_API_KEY"

  # The gateway's own fixed provider endpoints (catalog, onboarding and
  # credential checks). Under the network sandbox it attempts them on every
  # boot; they are blocked and recorded, and they are the only attempts a
  # scripted test may make.
  @gateway_provider_hosts ~w(api.anthropic.com api.openai.com chatgpt.com)

  @doc "Builds the run's template base once. `{:ok, run}` or `{:not_run, reason}`."
  def prepare(opts) do
    with :ok <- linux(),
         :ok <- tools(),
         :ok <- namespaces() do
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

      if code == 0 do
        {:ok, %{template: Path.join(root, "base"), root: root}}
      else
        {:not_run,
         "the scripted template base could not be prepared (exit #{code}); see #{root}/template-base.log"}
      end
    end
  end

  @doc """
  Prepares one sandbox: copies the template into `opts.base` and returns the
  gateway environment, the `loopback-ns.sh` argv prefix the gateway boots
  under, and the log paths kept as evidence.
  """
  def start(run, opts) do
    dir = Path.join(opts.dir, "scripted")
    File.mkdir_p!(dir)
    {_, 0} = System.cmd("cp", ["-a", run.template <> "/.", opts.base])

    handle = %{
      dir: dir,
      script: Path.join(dir, "model-script.json"),
      requests: Path.join(dir, "requests.jsonl"),
      egress: Path.join(dir, "egress.jsonl")
    }

    env = [
      {"ANTHROPIC_BASE_URL", "http://127.0.0.1:#{@fake_port}"},
      {"CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC", "1"},
      {@key_env, "placeholder"},
      # The template already holds the adapters; nothing may install inside.
      {"npm_config_offline", "true"}
    ]

    wrap = [
      "bash",
      script("sandbox/loopback-ns.sh"),
      "--dir",
      dir,
      "--expose",
      Integer.to_string(opts.port),
      "--fake-port",
      Integer.to_string(@fake_port),
      "--fake-script",
      handle.script,
      "--fake-log",
      handle.requests,
      "--"
    ]

    logs = [
      handle.requests,
      handle.egress,
      Path.join(dir, "fake_model.out"),
      Path.join(dir, "egress.out")
    ]

    {:ok, handle, %{env: env, wrap: wrap, logs: logs}}
  end

  @doc "Nothing to do: the sandbox's helpers exit with its gateway."
  def stop(_handle), do: :ok

  @doc "Writes the reply script for a sandbox (a map, encoded as JSON)."
  def script!(%{script: path}, script) when is_map(script) do
    File.write!(path <> ".tmp", JSON.encode!(script))
    File.rename!(path <> ".tmp", path)
  end

  @doc "The requests the fake model server received, oldest first."
  def requests(%{requests: path}), do: read_jsonl(path)

  @doc """
  `:ok` when every outside connection the sandbox attempted was one of the
  gateway's own fixed provider endpoints; otherwise `{:error, hosts}` with the
  other hosts. All attempts stay in `egress.jsonl`.
  """
  def assert_no_egress(handle) do
    hosts =
      handle
      |> attempts()
      |> Enum.map(&host/1)
      |> Enum.uniq()

    case hosts -- @gateway_provider_hosts do
      [] -> :ok
      other -> {:error, other}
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

  defp linux do
    case :os.type() do
      {:unix, :linux} -> :ok
      _ -> {:not_run, "needs network sandbox (Linux only)"}
    end
  end

  defp tools do
    case Enum.reject(~w(bash unshare ip python3), &System.find_executable/1) do
      [] ->
        :ok

      missing ->
        {:not_run, "needs network sandbox tools: #{Enum.join(missing, ", ")} not on PATH"}
    end
  end

  defp namespaces do
    case System.cmd("unshare", ["--user", "--map-root-user", "--net", "--mount", "true"],
           stderr_to_stdout: true
         ) do
      {_, 0} ->
        :ok

      {out, _} ->
        {:not_run,
         "needs network sandbox: unprivileged namespaces unavailable: #{String.trim(out)}"}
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
