# The opencode area: OpenCode in an archetype's sandbox, and on a satellite.
# See e2e/opencode_test.exs.

defmodule Tightbeam.E2E.OpenCodeSandboxTest do
  # An archetype's [sandbox] around OpenCode: bubblewrap on Linux, Seatbelt on
  # macOS. The outside names are real ones (see e2e/pi_launch_test.exs).
  use Tightbeam.E2E.Case, area: "opencode", legs: :none

  import Tightbeam.E2E.OpenCode

  alias Tightbeam.E2E
  alias Tightbeam.E2E.ArchetypeSandbox

  @moduletag timeout: 30 * 60_000
  @moduletag stands_in: "the language model"

  test "an agent of a sandboxed archetype reaches only what it is granted", context do
    gw = boot!(context, env: [ArchetypeSandbox.flag()])

    for {name, table} <- [
          {"open", ""},
          {"locked", ~s([sandbox.network]\ndomains = ["registry.npmjs.org"])}
        ] do
      file = Path.join(gw.tmp, "#{name}.toml")
      File.write!(file, ArchetypeSandbox.manifest(name, table))
      cli!(gw, ["identity", "edit", name, "--manifest", "--file", file])
    end

    open = spawn_opencode!(gw, ["--archetype", "open"])
    locked = spawn_opencode!(gw, ["--archetype", "locked"])
    answer!(gw, open, "Say OK")
    home = Path.join([gw.base, "homes", E2E.machine(), "opencode"])
    private = Path.join(gw.home, "private.txt")
    File.write!(private, "private")

    checks = [
      allowed: "curl -fsS -m 30 https://registry.npmjs.org",
      gateway: "tightbeam list",
      own_files: "echo mine > own.txt && cat own.txt",
      unlisted_domain: "curl -fsS -m 30 https://pypi.org",
      no_proxy: "curl -fsS -m 30 --noproxy '*' https://registry.npmjs.org",
      raw_socket: "#{timeout()}bash -c 'exec 3<>/dev/tcp/1.1.1.1/443'",
      dns: dns(),
      other_conversation: "cat '#{home}/data/opencode/opencode.db'",
      other_workdir: "ls '#{workdir(gw, open)}'",
      account_settings: "cat '#{home}/config/opencode/opencode.json'",
      user_home: "cat '#{private}'",
      outside_processes: outside_processes(gw)
    ]

    results = probe!(gw, locked, "locked", checks)

    assert ArchetypeSandbox.passed(results) == ~w(allowed gateway own_files),
           inspect(results, pretty: true, limit: :infinity)

    # Without a sandbox all of it is there to be reached.
    results = probe!(gw, open, "open", checks)

    assert ArchetypeSandbox.passed(results) ==
             checks |> Keyword.keys() |> Enum.map(&to_string/1) |> Enum.sort(),
           inspect(results, pretty: true, limit: :infinity)

    # Its conversation is one the sandbox shows it, after a restart too.
    assert [conversation] = conversations(gw, locked)
    gw = restart!(gw)
    probe!(gw, %{"history" => "run probe locked"})

    rules!(gw, [
      %{"id" => "AGAIN", "when" => %{"text" => "AGAIN"}, "reply" => %{"text" => "Again."}}
    ])

    assert ["Again."] = answer!(gw, locked, "AGAIN")
    assert [%{"probes" => ["history"]}] = requests(gw, "AGAIN")
    assert conversations(gw, locked) == [conversation]

    # Retiring it ends the sandbox and what runs in it.
    key = "opencode:sandbox:shared:#{locked}@#{E2E.machine()}"
    assert key in running(gw)
    cli!(gw, ["retire", "--session", locked])
    assert await(fn -> key not in running(gw) end), "the sandbox is still running"
  end

  if :os.type() == {:unix, :darwin} do
    defp timeout, do: ""
    defp dns, do: "dscacheutil -q host -a name example.com | grep ip_address"
    # They stay visible in the macOS sandbox, but it cannot signal them.
    defp outside_processes(gw), do: "kill -0 #{gw.gateway.os_pid}"
  else
    defp timeout, do: "timeout 20 "
    defp dns, do: "getent hosts example.com"
    defp outside_processes(_gw), do: "cat /proc/[0-9]*/comm | grep -x beam.smp"
  end

  defp probe!(gw, session, name, checks) do
    workdir = workdir(gw, session)
    command = ArchetypeSandbox.write_probe!(workdir, name, checks)

    rules!(gw, [
      %{
        "id" => "probe-#{name}",
        "when" => %{"text" => "run probe #{name}"},
        "reply" => %{"shell" => command},
        "then" => %{"text" => "Probed."}
      }
    ])

    answer!(gw, session, "Please run probe #{name}")
    results = ArchetypeSandbox.results(workdir, name)
    assert results, "no probe from #{name}: #{inspect(answers(gw, session))}"
    results
  end
end

defmodule Tightbeam.E2E.OpenCodeSatelliteTest do
  # A satellite's agents are launched through ssh. This one is a second base
  # directory on this machine behind its own sshd, so the ssh is real.
  use Tightbeam.E2E.Case, area: "opencode", legs: :none

  import Tightbeam.E2E.OpenCode

  alias Tightbeam.E2E.{ArchetypeSandbox, Satellite}

  @moduletag timeout: 30 * 60_000
  @moduletag stands_in: "the language model"

  test "opencode runs on a satellite, in a sandbox too", context do
    satellite = Satellite.start!(install!())
    path = Enum.join([satellite.bin, install!(), System.get_env("PATH")], ":")

    gw = boot!(context, path: path, env: [ArchetypeSandbox.flag()], advertise: true)

    base = ["--name", "satellite", "--base-dir", satellite.base, "--harness", "opencode"]
    cli!(gw, ["assimilate", "satellite" | base])
    endpoint = "http://127.0.0.1:#{gw.model_port}/v1"
    local = ["onboard", "local-openai", "--name", "fake", "--endpoint", endpoint]
    Satellite.cli!(satellite, gw.user, local)

    for {name, table} <- [{"away", ""}, {"away-locked", "[sandbox]"}] do
      file = Path.join(gw.tmp, "#{name}.toml")
      File.write!(file, ArchetypeSandbox.manifest(name, table, ["satellite"]))
      cli!(gw, ["identity", "edit", name, "--manifest", "--file", file])
    end

    sessions =
      for name <- ~w(away away-locked),
          do: spawn_opencode!(gw, ["--host", "satellite", "--archetype", name])

    for session <- sessions, do: assert(["OK"] = answer!(gw, session, "Say OK"))
    kept = Map.new(sessions, &{&1, conversations(gw, &1)})
    assert length(processes(satellite)) > 0

    gw =
      restart!(gw, [], fn ->
        assert await(fn -> processes(satellite) == [] end), "still running on the satellite"
        :ok
      end)

    for session <- sessions do
      assert ["OK"] = answer!(gw, session, "Say OK")
      assert conversations(gw, session) == kept[session]
      cli!(gw, ["retire", "--session", session])
    end

    assert await(fn -> not Enum.any?(running(gw), &(&1 =~ "sandbox:")) end),
           "the retired agent's sandbox is still running: #{inspect(running(gw))}"
  end

  defp processes(satellite) do
    {out, 0} = System.cmd("ps", ["-A", "-ww", "-o", "command="])
    launcher = Tightbeam.Harness.OpenCode.launcher_name()

    for line <- String.split(out, "\n", trim: true),
        line =~ satellite.base and line =~ launcher and not (line =~ "ssh "),
        do: line
  end
end
