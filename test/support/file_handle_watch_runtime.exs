[payload, base] = System.argv()
payload = Path.expand(payload)
^payload = Application.app_dir(:tightbeam) |> Path.expand()
false = File.exists?(base)
{:ok, _} = Application.ensure_all_started(:exqlite)
{:ok, _} = Application.ensure_all_started(:crypto)
Application.put_env(:tightbeam, :autostart, false)
Application.put_env(:tightbeam, :base_dir, base)
Application.put_env(:tightbeam, :fixture_harness, true)
Application.put_env(:tightbeam, :local_host_name, "testhost")
alias Tightbeam.{Boot, DB, Harness, Model}

{:ok, db} =
  DB.start_link(path: Path.join(base, "state.db"), name: DB, guard_inputs: [])

:ignore = Boot.start_link(%{base_dir: base})
marker = File.read!(Path.join(base, "build-owner.json"))
:ok = GenServer.stop(db)

File.write!(Path.join(base, ".soak-arena"), "tightbeam recovery acceptance arena v1\n")
Tightbeam.RecoveryFixture.place_adapter!(base, seed_credential: false)
tripwire = Path.join(base, "forbidden-execution.log")
bin = Path.join(base, "fixture-bin")
File.mkdir_p!(bin)
# These are synthetic CLI probes, never harness adapters or provider clients.
for name <- ["claude", "codex", "fixture"] do
  path = Path.join(bin, name)

  File.write!(path, """
  #!/bin/sh
  if [ '#{name}' = codex ] && [ "$#" = 2 ] && [ "$1" = --dangerously-bypass-hook-trust ] && [ "$2" = --version ]; then
    shift
  fi
  if [ "$#" = 1 ] && [ "$1" = --version ]; then
    echo '#{name} fixture-only 0.0.0'
    exit 0
  fi
  echo '#{name}: forbidden non-probe' >> "$GUARD_TRIPWIRE"
  exit 64
  """)

  File.chmod!(path, 0o755)
end

for name <- ["npm", "ssh"] do
  path = Path.join(bin, name)
  File.write!(path, "#!/bin/sh\necho '#{name}: forbidden' >> \"$GUARD_TRIPWIRE\"\nexit 64\n")
  File.chmod!(path, 0o755)
end

System.put_env("GUARD_TRIPWIRE", tripwire)
System.put_env("PATH", bin <> ":" <> System.fetch_env!("PATH"))
for module <- Harness.all(), key <- module.credential_env_vars(), do: System.delete_env(key)

for name <- ["claude", "codex", "fixture", "npm", "ssh"] do
  true = System.find_executable(name) == Path.join(bin, name)
end

for module <- Harness.all(), Harness.npm_adapter?(module) do
  %{input: %{profile: profile}} =
    Enum.find(
      module.conformance_vectors()["ensure_adapter"],
      &(&1.case == "local_present")
    )

  true = File.exists?(Path.join(base, "adapters/node_modules/.bin/#{profile.adapter_bin}"))
end

File.mkdir_p!(Path.join(base, "work"))
Application.put_env(:tightbeam, :cwd, Path.join(base, "work"))
Application.put_env(:tightbeam, :port, 0)
Application.put_env(:tightbeam, :default_harness, :fixture)
Application.put_env(:tightbeam, :default_model, Model.new("fixture-model"))
Application.put_env(:tightbeam, :autostart, true)
Application.put_env(:tightbeam, :drain_timeout_ms, 1_000)

Application.put_env(:tightbeam, :file_handle_check_ms, 100)

defmodule FileHandleWarningProbe do
  def log(%{msg: {:string, text}}, %{config: %{pid: pid}}),
    do: send(pid, {:log_warning, IO.chardata_to_string(text)})

  def log(_event, _config), do: :ok
end

:ok =
  :logger.add_handler(:file_handle_warning_probe, FileHandleWarningProbe, %{
    level: :warning,
    config: %{pid: self()}
  })

{:ok, _apps} = Application.ensure_all_started(:tightbeam)

import ExUnit.Assertions

if File.exists?("/proc/self/limits") do
  watch = Process.whereis(Tightbeam.FileHandleWatch)
  assert is_pid(watch)
  [_, soft] = Regex.run(~r/^Max open files\s+(\d+)\s/m, File.read!("/proc/self/limits"))
  limit = String.to_integer(soft)
  # The test runs the gateway under a lowered soft limit.
  assert limit == String.to_integer(System.fetch_env!("FILE_HANDLE_SOFT_LIMIT"))

  warnings = fn timeout ->
    receive do
      {:log_warning, "gateway open file handles at " <> _ = text} -> text
    after
      timeout -> nil
    end
  end

  # The gateway at rest stays below the threshold.
  assert warnings.(500) == nil

  open_past_threshold = fn ->
    {:ok, open_now} = File.ls("/proc/self/fd")
    needed = div(limit * 85, 100) - length(open_now)
    assert needed > 0

    for _ <- 1..needed do
      {:ok, fd} = :file.open(Path.join(base, "state.db"), [:raw, :read])
      fd
    end
  end

  held = open_past_threshold.()
  text = warnings.(5_000)
  assert text, "no file-handle warning after crossing 80% of #{limit}"
  [_, count] = Regex.run(~r/^gateway open file handles at (\d+) of soft limit #{limit} /, text)

  facts = fn ->
    {:ok, rows} =
      Tightbeam.DB.query(
        Tightbeam.DB,
        "SELECT origin, payload IS NULL FROM condition_facts WHERE kind=?1 AND scope=?2 ORDER BY id",
        ["gateway.file-handles-high", "gateway"]
      )

    Enum.map(rows, fn [origin, no_payload] -> {origin, no_payload} end)
  end

  # The warning is logged just before the fact is filed.
  await_facts = fn n ->
    Enum.find_value(1..50, facts.(), fn _ ->
      found = facts.()
      if length(found) >= n, do: found, else: Process.sleep(100) && nil
    end)
  end

  count = String.to_integer(count)
  assert count * 100 > limit * 80

  assert await_facts.(1) == [{"process:tightbeam", 1}]

  # A standing condition repeats neither the warning nor the fact on each check.
  assert warnings.(1_000) == nil
  assert length(facts.()) == 1

  # Dropping below the threshold re-arms the warning for the next crossing.
  Enum.each(held, &(:ok = :file.close(&1)))
  Process.sleep(500)
  held = open_past_threshold.()
  assert warnings.(5_000), "no warning after a second crossing"
  assert length(await_facts.(2)) == 2
  Enum.each(held, &(:ok = :file.close(&1)))
  Process.sleep(500)

  # A jump straight to exhaustion still warns and files the fact. A check that
  # runs while the handles are being taken can still list them, and reports the
  # count it saw; one that runs at the limit cannot, and reports that.
  exhaust = fn exhaust, held ->
    case :file.open(Path.join(base, "state.db"), [:raw, :read]) do
      {:ok, fd} -> exhaust.(exhaust, [fd | held])
      {:error, :emfile} -> held
    end
  end

  held = exhaust.(exhaust, [])
  text = warnings.(5_000)
  Enum.each(held, &(:ok = :file.close(&1)))

  assert text, "no file-handle warning after exhausting #{limit}"

  case Regex.run(
         ~r/^gateway open file handles at (\d+) of soft limit #{limit} \(above 80%\)$/,
         text
       ) do
    [_, count] ->
      assert String.to_integer(count) * 100 > limit * 80

    nil ->
      assert text ==
               "gateway open file handles at unknown (emfile) of soft limit #{limit} (above 80%)"
  end

  assert length(await_facts.(3)) == 3
else
  assert Process.whereis(Tightbeam.FileHandleWatch) == nil
end

IO.puts("file-handle-watch: ok")
