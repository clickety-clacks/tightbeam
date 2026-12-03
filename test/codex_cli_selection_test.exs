defmodule Tightbeam.CodexCliSelectionTest do
  use ExUnit.Case, async: true

  alias Tightbeam.Harness.{Codex, CodexCli, Support}

  @tag :tmp_dir
  test "launch and version reporting agree for explicit, native and bundled Codex", %{
    tmp_dir: dir
  } do
    native = executable!(dir, "codex", "native")
    pinned = executable!(dir, "pinned codex", "explicit")
    missing = Path.join(dir, "missing")
    empty_path = Path.join(dir, "empty")
    File.mkdir!(empty_path)

    adapter = Path.join(dir, "codex-acp")

    File.write!(adapter, ~S"""
    #!/bin/sh
    if [ "${1:-}" = cli ]; then shift; fi
    if [ -n "${CODEX_PATH:-}" ]; then exec "$CODEX_PATH" "$@"; fi
    printf 'codex-cli bundle
    '
    """)

    File.chmod!(adapter, 0o755)

    for {path, override, selected, label} <- [
          {dir, nil, native, "native"},
          {dir, pinned, pinned, "explicit"},
          {empty_path, nil, adapter <> " cli", "bundle"},
          {dir, "", adapter <> " cli", "bundle"}
        ] do
      env = [{"PATH", path}, {"CODEX_PATH", override}]

      target = %{
        adapter_binary: adapter,
        cwd: dir,
        timeout: 5_000,
        local_probe_env: fn ["PATH", "CODEX_PATH"] -> Enum.reject(env, &is_nil(elem(&1, 1))) end,
        selector_run: fn [command | args] -> System.cmd(command, args, env: env) end
      }

      assert {:ok, %{bin: ^selected, version: version}} = Codex.probe_cli(target)
      assert version == "codex-cli " <> label

      [command | args] = CodexCli.launch_command(adapter, false)
      assert System.cmd(command, args, env: env) == {version <> "\n", 0}

      # SSH joins and parses the remote command's words on the target.
      remote = Enum.join(CodexCli.launch_command(adapter, true), " ")
      assert System.cmd("/bin/sh", ["-c", remote], env: env) == {version <> "\n", 0}
    end

    env = [{"PATH", dir}, {"CODEX_PATH", missing}]
    [command | args] = CodexCli.launch_command(adapter, false)
    assert {"", 127} = System.cmd(command, args, env: env)
  end

  defp executable!(dir, name, label) do
    path = Path.join(dir, name)
    File.write!(path, "#!/bin/sh\nprintf '%s\\n' #{Support.shell_quote("codex-cli " <> label)}\n")
    File.chmod!(path, 0o755)
    path
  end
end
