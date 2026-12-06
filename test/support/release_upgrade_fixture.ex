defmodule Tightbeam.ReleaseUpgradeFixture do
  @moduledoc false

  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [on_exit: 1]

  @fixtures Path.expand("../fixtures/releases", __DIR__)
  @boot "release_upgrade_boot.exs"

  def fixture_runtime do
    tmp = Path.join(System.tmp_dir!(), "release-upgrade-#{Tightbeam.Id.uuid4()}")
    on_exit(fn -> File.rm_rf!(tmp) end)
    runtime = Tightbeam.GuardRuntimeFixture.prepare!(tmp, @boot)
    File.mkdir_p!(runtime.base)

    File.write!(
      Path.join(runtime.base, ".soak-arena"),
      "tightbeam recovery acceptance arena v1\n"
    )

    Tightbeam.RecoveryFixture.place_adapter!(runtime.base, seed_credential: false)
    runtime
  end

  def restore(filename) do
    runtime = fixture_runtime()
    db = Path.join(runtime.base, "state.db")
    dump = Path.join(@fixtures, filename)
    assert {"", 0} = System.cmd("sqlite3", ["-batch", "-bail", db, ".read \"#{dump}\""])
    assert intact?(db)
    {runtime, db}
  end

  def boot(runtime, db, extra_env) do
    stamp =
      if File.exists?(db),
        do: db |> sqlite("SELECT shape FROM schema_stamp") |> String.trim(),
        else: ""

    env = runtime.env ++ [{"npm_config_offline", "true"}] ++ extra_env

    Port.open({:spawn_executable, runtime.executable}, [
      :binary,
      :exit_status,
      :stderr_to_stdout,
      {:line, 8192},
      {:args, runtime.args ++ [stamp]},
      {:env,
       Enum.map(env, fn
         {key, nil} -> {String.to_charlist(key), false}
         {key, value} -> {String.to_charlist(key), String.to_charlist(value)}
       end)}
    ])
  end

  def await_exit(port, ready? \\ false, output \\ []) do
    receive do
      {^port, {:data, {:eol, "UPGRADE_READY"}}} -> await_exit(port, true, output)
      {^port, {:data, {_, line}}} -> await_exit(port, ready?, [line | output])
      {^port, {:exit_status, status}} -> {status, ready?, boot_log(output)}
    after
      30_000 -> flunk("upgrade subprocess did not exit:\n#{boot_log(output)}")
    end
  end

  def boot_log(output), do: output |> Enum.reverse() |> Enum.join("\n")

  def sqlite(db, statement) do
    assert {result, 0} = System.cmd("sqlite3", ["-batch", "-bail", db, statement])
    result
  end

  def intact?(db), do: sqlite(db, "PRAGMA integrity_check; PRAGMA foreign_key_check;") == "ok\n"
end
