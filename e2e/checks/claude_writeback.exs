# Standalone regression journey for the runner's own credential lifecycle.
# The CLI credential writer is synthetic; no provider or real sign-in is used.
root = Path.expand("../..", __DIR__)

Kernel.ParallelCompiler.compile(
  Enum.map(~w(e2e harnesses model_source sandbox), &Path.join(root, "e2e/support/#{&1}.ex"))
)

ExUnit.start()

defmodule Tightbeam.E2E.ClaudeWritebackCheck do
  use ExUnit.Case, async: false
  import Bitwise
  alias Tightbeam.E2E.{Harnesses, Sandbox}

  setup do
    root = Path.join(System.tmp_dir!(), "claude-writeback-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    keys = Path.join(root, "keys")
    File.mkdir_p!(keys)
    stored = Path.join(keys, ".credentials.json")
    File.write!(stored, credential("initial"))
    File.write!(Path.join(keys, "kind"), "subscription")
    h = %{name: "claude", kind: "subscription", keys_dir: keys, model: "synthetic"}
    %{root: root, stored: stored, h: h}
  end

  test "two throwaway probes preserve successive renewals and atomically replace the source", c do
    bin = Path.join(c.root, "bin")
    File.mkdir_p!(bin)
    cli = Path.join(bin, "claude")
    old_path = System.get_env("PATH")
    on_exit(fn -> System.put_env("PATH", old_path) end)
    System.put_env("PATH", bin <> ":" <> old_path)

    for {before, renewed, exit} <- [{"initial", "first", 0}, {"first", "second", 1}] do
      # A hard link retains the old inode: an in-place overwrite fails this
      # assertion even if the final JSON and permissions happen to be correct.
      link = Path.join(c.root, "old-#{before}")
      File.ln!(c.stored, link)
      old = File.read!(c.stored)

      File.write!(cli, """
      #!/bin/sh
      grep -q '#{before}' "$CLAUDE_CONFIG_DIR/.credentials.json" || exit 9
      cat > "$CLAUDE_CONFIG_DIR/.credentials.json" <<'FIXTURE'
      #{credential(renewed)}
      FIXTURE
      exit #{exit}
      """)

      File.chmod!(cli, 0o700)
      result = Harnesses.real_credential(c.h, c.root)

      if exit == 0,
        do: assert(result == {:ok, "subscription"}),
        else: assert(match?({:not_run, _}, result))

      assert String.trim(File.read!(c.stored)) == credential(renewed)
      assert File.read!(link) == old
      assert (File.stat!(c.stored).mode &&& 0o777) == 0o600
      refute File.exists?(Path.join(c.root, "probe-claude"))
      assert Path.wildcard(c.stored <> ".*.tmp") == []
    end
  end

  test "unchanged, missing, empty, corrupt, invalid and API-key copies leave the source alone",
       c do
    used = Path.join(c.root, "used")
    old = File.read!(c.stored)
    inode = File.stat!(c.stored).inode

    invalid = [
      old,
      "",
      "{broken",
      "null",
      "{}",
      credential("expired", 0),
      credential("", System.system_time(:millisecond) + 600_000),
      ~s({"claudeAiOauth":{"accessToken":"access","refreshToken":" ","expiresAt":9999999999999}}),
      ~s({"claudeAiOauth":{"accessToken":1,"refreshToken":"refresh","expiresAt":9999999999999}})
    ]

    for bytes <- invalid do
      File.write!(used, bytes)
      Harnesses.write_back_credential(c.h, used)
      assert File.read!(c.stored) == old
      assert File.stat!(c.stored).inode == inode
    end

    File.rm!(used)
    Harnesses.write_back_credential(c.h, used)
    assert File.read!(c.stored) == old
    File.write!(used, credential("rotated"))
    Harnesses.write_back_credential(%{c.h | kind: "api_key"}, used)
    assert File.read!(c.stored) == old
    File.rm!(c.stored)
    Harnesses.write_back_credential(c.h, used)
    refute File.exists?(c.stored)
    assert Path.wildcard(c.stored <> ".*.tmp") == []
  end

  test "sandbox teardown returns its renewed copy before releasing its holder", c do
    Sandbox.init_registry()
    base = Path.join(c.root, "base")
    used = Path.join([base, "homes", Tightbeam.E2E.machine(), "claude", ".credentials.json"])
    File.mkdir_p!(Path.dirname(used))
    File.write!(used, credential("teardown"))
    parent = self()

    holder =
      spawn(fn ->
        receive do
          :release -> send(parent, {:released, File.read!(c.stored)})
        end
      end)

    :ets.insert(
      :tightbeam_e2e_sandboxes,
      {:fixture,
       %{gateway: nil, scripted: nil, credential_holder: holder, harness: c.h, base: base}}
    )

    assert :ok = Sandbox.stop(:fixture)
    assert_receive {:released, bytes}
    assert bytes == credential("teardown")
    assert (File.stat!(c.stored).mode &&& 0o777) == 0o600
  end

  defp credential(token, expiry \\ System.system_time(:millisecond) + 600_000) do
    JSON.encode!(%{
      "claudeAiOauth" => %{
        "accessToken" => token,
        "refreshToken" => "synthetic-refresh-#{token}",
        "expiresAt" => expiry
      }
    })
  end
end
