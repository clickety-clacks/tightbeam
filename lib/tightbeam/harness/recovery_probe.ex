defmodule Tightbeam.Harness.RecoveryProbe do
  @moduledoc false

  alias Tightbeam.{ErrorDiagnostic, Homes, Placement}
  alias Tightbeam.Harness.Support

  @error_limit 512
  @help_output_limit 65_536
  @selection_output_limit 4_096
  @node_unavailable_exit 69
  @node_ready "tightbeam-node-ready\n"

  def run(adapter, base_dir, db, route, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    adapter.recovery_probe(base_dir, db, route, deadline)
  rescue
    error -> {:inconclusive, diagnostic(error)}
  catch
    kind, reason -> {:inconclusive, diagnostic({kind, reason})}
  end

  def route_context(base_dir, db, %{"host" => host}, adapter, pin_name) do
    with {:ok, host_config} <- Map.fetch(Placement.hosts(base_dir, db), host),
         path when is_binary(path) and path != "" <-
           Placement.toolchain_path_preview(%{base_dir: base_dir, db: db}, host) do
      home = Homes.home_path(host_config.base_dir, host, adapter.id())

      pin =
        Enum.find_value(Placement.env_overlays(db, host, adapter.wire_name()), fn
          %{name: ^pin_name, value: value} -> value
          _ -> nil
        end)

      {:ok, %{host: host_config, path: path, home: home, pin: pin}}
    else
      _ -> {:uncheckable, "the constituent route cannot be resolved"}
    end
  end

  def select_binary(context, deadline, selector, decode) do
    timeout_ms = remaining(deadline)

    if timeout_ms <= 0 do
      {:inconclusive, "recovery check timed out during binary selection"}
    else
      root = Path.join(context.host.base_dir, "adapters")
      command = selection_script(context.path, context.home, selector.(root))

      case port_command(context.host, command, timeout_ms, @selection_output_limit,
             stderr_to_stdout: false
           ) do
        {:exit, 0, @node_ready <> output} ->
          decode.(output)

        {:exit, _status, @node_ready <> _output} ->
          {:uncheckable, "the selected harness CLI is unavailable"}

        {:exit, _status, _output} ->
          {:uncheckable, "Node.js is unavailable for the recovery check"}

        {:timeout, output} ->
          {:inconclusive, diagnostic(output)}

        {:transport_error, output} ->
          {:inconclusive, diagnostic(output)}

        {:error, reason} ->
          {:uncheckable, diagnostic(reason)}
      end
    end
  end

  defp selection_script(path, home, selector) do
    env = ~s(env -i PATH="$probe_path" HOME=#{Support.shell_quote(home)})

    # Resolve through the host's configured PATH while HOME still belongs to
    # the account running the shell. The selector itself confirms Node started.
    """
    probe_path=#{shell_path_assignment(path)}
    probe_node=$(PATH="$probe_path" node -p 'process.execPath') || exit #{@node_unavailable_exit}
    case "$probe_node" in
      /*) ;;
      *) exit #{@node_unavailable_exit} ;;
    esac
    [ -x "$probe_node" ] || exit #{@node_unavailable_exit}
    exec #{env} #{selector}
    """
  end

  def node_selector(script, args) do
    # This prefix distinguishes Node startup failures from selector failures
    # without spawning another Node process to check the scrubbed environment.
    script = "process.stdout.write(#{JSON.encode!(@node_ready)});\n" <> script
    ~s("$probe_node" -e ) <> Enum.map_join([script | args], " ", &Support.shell_quote/1)
  end

  def remaining(deadline),
    do: max(deadline - System.monotonic_time(:millisecond), 0)

  def inspect_options(context, binary, help_args, required, deadline, env) do
    timeout_ms = remaining(deadline)

    if timeout_ms <= 0 do
      {:inconclusive, "recovery check timed out during capability inspection"}
    else
      case inspect_cli(context, binary, help_args, timeout_ms, env) do
        {:ok, help} ->
          if options_present?(help, required),
            do: :ok,
            else: {:uncheckable, "required harness options are unavailable"}

        {:timeout, output} ->
          {:inconclusive, diagnostic(output)}

        {:transport_error, output} ->
          {:inconclusive, diagnostic(output)}

        {:exit, status, output} ->
          {:uncheckable, diagnostic({:help_exit, status, output})}

        {:error, reason} ->
          {:uncheckable, diagnostic(reason)}
      end
    end
  end

  def inspect_cli(context, binary, args, timeout_ms, env) do
    run_cli(context, binary, args, timeout_ms, @help_output_limit, env: env, capture_stdout: true)
  end

  def request(context, binary, args, deadline, opts) do
    case remaining(deadline) do
      0 ->
        {:inconclusive, "recovery check timed out before the route request"}

      timeout_ms ->
        case run_cli(context, binary, args, timeout_ms, @error_limit, opts) do
          {:ok, _bounded_stderr} -> {:succeeded, nil}
          {:exit, _status, error} -> {:failed, error}
          {:timeout, error} -> {:inconclusive, error}
          {:transport_error, output} -> {:inconclusive, diagnostic(output)}
          {:error, reason} -> {:failed, diagnostic(reason)}
        end
    end
  end

  defp options_present?(help, required) do
    listed =
      Regex.scan(~r/(?<![A-Za-z0-9_-])--?[A-Za-z0-9][A-Za-z0-9-]*/, help)
      |> List.flatten()
      |> MapSet.new()

    Enum.all?(required, &MapSet.member?(listed, &1))
  end

  defp run_cli(context, binary, args, timeout_ms, capture_limit, opts) do
    script =
      cli_script(binary, args, context, opts[:schema], opts[:capture_stdout], opts[:env])

    case port_command(context.host, script, timeout_ms, capture_limit) do
      {:exit, 0, output} -> {:ok, output}
      other -> other
    end
  end

  defp cli_script(
         binary,
         args,
         %{path: path, home: home},
         schema,
         capture_stdout?,
         environment
       ) do
    schema_setup =
      if schema do
        "schema=$(mktemp \"${TMPDIR:-/tmp}/tightbeam-hhrc-schema.XXXXXX\") || exit 70\n" <>
          "printf %s #{Support.shell_quote(schema)} > \"$schema\" || exit 70\n"
      else
        ""
      end

    args =
      Enum.map_join(args, " ", fn
        :scratch -> "\"$scratch\""
        :schema -> "\"$schema\""
        value -> Support.shell_quote(value)
      end)

    environment = Enum.map_join(environment, &env_assignment/1)
    path_assignment = shell_path_assignment(path)

    executable =
      binary
      |> List.wrap()
      |> Enum.map_join(" ", &Support.shell_quote/1)

    command =
      "env -i PATH=#{path_assignment} HOME=#{Support.shell_quote(home)}#{environment} " <>
        executable <> " " <> args

    stdout_redirect = if capture_stdout?, do: "", else: " >/dev/null"

    "set -f\nscratch=$(mktemp -d \"${TMPDIR:-/tmp}/tightbeam-hhrc.XXXXXX\") || exit 70\n" <>
      "trap 'rm -rf \"$scratch\" >/dev/null 2>&1 || :; " <>
      "if [ -n \"${schema:-}\" ]; then rm -f \"$schema\"; fi' EXIT HUP INT TERM\n" <>
      schema_setup <>
      "cd \"$scratch\" || exit 70\n" <>
      command <> stdout_redirect <> "\n"
  end

  defp env_assignment({name, {:file, path}}),
    do: " #{name}=\"$(cat #{Support.shell_quote(path)} 2>/dev/null)\""

  defp env_assignment({name, value}), do: " #{name}=#{Support.shell_quote(value)}"

  defp shell_path_assignment(path) do
    if String.ends_with?(path, ":$PATH") do
      prefix = String.trim_trailing(path, ":$PATH")
      Support.shell_quote(prefix) <> ":\"$PATH\""
    else
      Support.shell_quote(path)
    end
  end

  defp port_command(host_config, script, timeout_ms, capture_limit, opts \\ []) do
    local? = is_nil(host_config.ssh)
    # The child gets no stdin. `codex exec` otherwise waits for end of input on the
    # open pipe. The redirect is inside the script, so ssh's remote shell gets it too.
    script = "exec </dev/null\n" <> script

    {executable, args} =
      if local? do
        {"/bin/sh", ["-c", script]}
      else
        ssh = System.find_executable("ssh") || "ssh"
        {ssh, Support.ssh_opts() ++ [host_config.ssh, "sh", "-c", Support.shell_quote(script)]}
      end

    # Selection results are structured. Leave transport diagnostics on stderr.
    port_opts = [:binary, :exit_status, :hide, {:args, args}]

    port_opts =
      if opts[:stderr_to_stdout] == false, do: port_opts, else: [:stderr_to_stdout | port_opts]

    port = Port.open({:spawn_executable, executable}, port_opts)

    result =
      collect_port(port, System.monotonic_time(:millisecond) + timeout_ms, capture_limit, "")

    case result do
      {:exit, 255, output} when not local? -> {:transport_error, output}
      other -> other
    end
  rescue
    error -> {:error, error}
  end

  defp collect_port(port, deadline, limit, captured) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^port, {:data, data}} ->
        captured = append_bounded(captured, data, limit)
        collect_port(port, deadline, limit, captured)

      {^port, {:exit_status, status}} ->
        {:exit, status, captured}
    after
      remaining ->
        close_port(port)
        {:timeout, captured}
    end
  end

  defp append_bounded(existing, data, limit) do
    remaining = max(limit - byte_size(existing), 0)

    if remaining == 0,
      do: existing,
      else: existing <> binary_part(data, 0, min(remaining, byte_size(data)))
  end

  defp close_port(port) do
    try do
      Port.close(port)
    rescue
      _ -> :ok
    end
  end

  defp sanitize_excerpt(nil), do: nil

  defp sanitize_excerpt(value) do
    value
    |> to_string()
    |> ErrorDiagnostic.redact_text()
    |> String.slice(0, @error_limit)
  end

  def diagnostic(reason), do: reason |> inspect() |> sanitize_excerpt()
end
