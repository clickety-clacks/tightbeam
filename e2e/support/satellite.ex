defmodule Tightbeam.E2E.Satellite do
  @moduledoc """
  A second machine for a gateway to run harnesses on, named `satellite` to ssh:
  a base directory of its own behind an `sshd` of its own, on this machine.
  """

  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [on_exit: 1]

  alias Tightbeam.E2E

  @doc """
  Starts the machine. Programs of its commands are found in the folders `path`
  names, then where this run finds them. Returns its `:dir`, its `:base` and
  `:bin`, which goes first on the gateway's `PATH`.
  """
  def start!(path) do
    dir =
      Path.join([
        E2E.config().run_root,
        "tests",
        "s#{System.unique_integer([:positive, :monotonic])}"
      ])

    for sub <- ~w(home tmp base bin), do: File.mkdir_p!(Path.join(dir, sub))
    File.chmod!(dir, 0o700)
    port = free_port()

    for key <- ~w(host_key user_key) do
      {out, code} =
        System.cmd(
          "ssh-keygen",
          ["-q", "-t", "ed25519", "-N", "", "-f", Path.join(dir, key)],
          stderr_to_stdout: true
        )

      assert code == 0, "ssh-keygen failed: #{out}"
    end

    File.write!(
      Path.join(dir, "known_hosts"),
      "[127.0.0.1]:#{port} " <> File.read!(Path.join(dir, "host_key.pub"))
    )

    {user, 0} = System.cmd("id", ["-un"])
    ssh_config = Path.join(dir, "ssh_config")

    File.write!(ssh_config, """
    Host satellite
      HostName 127.0.0.1
      Port #{port}
      User #{String.trim(user)}
      IdentityFile #{dir}/user_key
      IdentitiesOnly yes
      UserKnownHostsFile #{dir}/known_hosts
    """)

    # ssh reads its configuration from the account's home, not from HOME, so the
    # gateway's PATH gets an ssh and scp that name this one.
    for name <- ~w(ssh scp) do
      file = Path.join([dir, "bin", name])

      File.write!(
        file,
        "#!/bin/sh\nexec #{System.find_executable(name)} -F #{ssh_config} \"$@\"\n"
      )

      File.chmod!(file, 0o755)
    end

    sshd_config = Path.join(dir, "sshd_config")

    File.write!(sshd_config, """
    Port #{port}
    ListenAddress 127.0.0.1
    HostKey #{dir}/host_key
    AuthorizedKeysFile #{dir}/user_key.pub
    StrictModes no
    PasswordAuthentication no
    KbdInteractiveAuthentication no
    UsePAM no
    PidFile none
    SetEnv HOME=#{dir}/home TMPDIR=#{dir}/tmp TIGHTBEAM_SESSION_DISCOVERY_ROOT=#{dir} "PATH=#{path}:#{System.get_env("PATH")}"
    Subsystem sftp internal-sftp
    """)

    sshd =
      Port.open({:spawn_executable, System.find_executable("sshd") || "/usr/sbin/sshd"}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        args: ["-D", "-f", sshd_config, "-E", Path.join(dir, "sshd.log")]
      ])

    {:os_pid, os_pid} = Port.info(sshd, :os_pid)
    on_exit(fn -> System.cmd("kill", [Integer.to_string(os_pid)], stderr_to_stdout: true) end)
    await_listening!(port, 30_000)

    %{dir: dir, base: Path.join(dir, "base"), bin: Path.join(dir, "bin")}
  end

  @doc "Runs the satellite's own `tightbeam` over ssh, as `user`, with `env` added."
  def cli!(satellite, user, args, stdin \\ "", env \\ []) do
    command =
      Enum.map_join(
        ["env", "TIGHTBEAM_BASE_DIR=#{satellite.base}"] ++
          Enum.map(env, fn {name, value} -> "#{name}=#{value}" end) ++
          ["#{satellite.base}/bin/tightbeam"] ++ args ++ ["--as-user", user],
        " ",
        &"'#{&1}'"
      )

    {out, code} =
      System.cmd(
        "sh",
        [
          "-c",
          "printf %s \"$1\" | \"$2\" satellite \"cd && $3\"",
          "sh",
          stdin,
          Path.join(satellite.bin, "ssh"),
          command
        ],
        stderr_to_stdout: true
      )

    assert code == 0, "#{Enum.join(args, " ")} on the satellite failed (exit #{code}): #{out}"
  end

  defp await_listening!(port, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms

    Stream.repeatedly(fn ->
      case :gen_tcp.connect(~c"127.0.0.1", port, [], 500) do
        {:ok, socket} ->
          :gen_tcp.close(socket)
          :ok

        _ ->
          if System.monotonic_time(:millisecond) > deadline,
            do: raise("sshd did not listen on #{port}")

          Process.sleep(200)
          nil
      end
    end)
    |> Enum.find(& &1)
  end

  defp free_port do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1}, reuseaddr: true)
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    port
  end
end
