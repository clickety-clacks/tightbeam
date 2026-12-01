defmodule Tightbeam.Harness.Claude.RecoveryProbe do
  @moduledoc false

  alias Tightbeam.Credentials
  alias Tightbeam.Harness.{Claude, ClaudeCli, RecoveryProbe, Support}

  @help_options ~w(-p --tools --model --safe-mode --strict-mcp-config --no-session-persistence --output-format)
  @prompt ~s(Reply with exactly {"ok":true}.)

  def run(base_dir, db, route, deadline) do
    with {:ok, context} <-
           RecoveryProbe.route_context(base_dir, db, route, Claude, "CLAUDE_CODE_EXECUTABLE"),
         {:ok, kind} <- credential_kind(route["host"]),
         {:ok, binary} <-
           RecoveryProbe.select_binary(
             context,
             deadline,
             &selection_command(&1, context.pin, context.host),
             &decode_selected_binary/1
           ),
         :ok <-
           RecoveryProbe.inspect_options(
             context,
             binary,
             ["--help"],
             @help_options,
             deadline,
             environment(context.home, :subscription)
           ) do
      args = [
        "-p",
        "--tools",
        "",
        "--model",
        route["model"],
        "--safe-mode",
        "--strict-mcp-config",
        "--no-session-persistence",
        "--output-format",
        "json",
        @prompt
      ]

      RecoveryProbe.request(context, binary, args, deadline, env: environment(context.home, kind))
    end
  end

  defp selection_command(root, pin, host_config) do
    override =
      if is_nil(pin) do
        ~S(${CLAUDE_CODE_EXECUTABLE+CLAUDE_CODE_EXECUTABLE="$CLAUDE_CODE_EXECUTABLE"} )
      else
        "CLAUDE_CODE_EXECUTABLE=#{Support.shell_quote(pin)} "
      end

    cwd = if host_config.ssh, do: "", else: Application.get_env(:tightbeam, :cwd, File.cwd!())
    ["node", "-e", script | args] = ClaudeCli.selection_args(Claude.installed_adapter(root), cwd)

    override <> RecoveryProbe.node_selector(script, args)
  end

  defp decode_selected_binary(output) do
    case ClaudeCli.selection_result(output, "the recovery route host") do
      {:ok, %{"command" => command}} -> {:ok, command}
      {:error, %{message: message}} -> {:uncheckable, message}
    end
  end

  defp credential_kind(host) do
    server = Credentials.server(host)

    case GenServer.whereis(server) do
      nil ->
        # Match Placement's established fallback when no credential owner is running.
        {:ok, :subscription}

      _pid ->
        case Credentials.kind(Claude.credential_provider(), server) do
          :api_key -> {:ok, :api_key}
          kind when kind in [:subscription, :none] -> {:ok, :subscription}
          _reason -> {:uncheckable, "the constituent route cannot be resolved"}
        end
    end
  rescue
    _error -> {:uncheckable, "the constituent route cannot be resolved"}
  end

  defp environment(home, :api_key) do
    [
      {"CLAUDE_CONFIG_DIR", home},
      {"ANTHROPIC_API_KEY", {:file, Path.join(home, ".credentials.json")}}
    ]
  end

  defp environment(home, :subscription), do: [{"CLAUDE_CONFIG_DIR", home}]
end
