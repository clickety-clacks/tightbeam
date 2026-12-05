defmodule Tightbeam.Harness.CapacityProbeTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Tightbeam.Harness.{CapacityProbe, Support}

  @cli Path.expand("../../../cli/target/release/tightbeam", __DIR__)
  @credential_warning "capacity probe: invalid credential JSON (Syntax)"

  @tag :tmp_dir
  test "the local launcher reports a credential parse category and preserves the typed refusal",
       %{tmp_dir: dir} do
    credential = malformed_credential(dir)
    target = %{host_config: %{ssh: nil}, sh: &Support.system_cmd_out/1}

    log =
      capture_log(fn ->
        assert CapacityProbe.read(target, @cli, :openai, credential) ==
                 {:error, %{code: "CREDENTIAL_REJECTED"}}
      end)

    assert log =~ @credential_warning
    refute log =~ credential
    refute log =~ "private-account-marker"
  end

  @tag :tmp_dir
  test "the SSH launcher passes only exact probe warnings and keeps the probe result",
       %{tmp_dir: dir} do
    credential = malformed_credential(dir)
    ssh = Path.join(dir, "ssh")

    File.write!(ssh, ~S"""
    #!/bin/sh
    printf '%s\n' 'private-ssh-marker' >&2
    shift 5
    exec sh -c "$*"
    """)

    probe = Path.join(dir, "probe")

    File.write!(probe, """
    #!/bin/sh
    printf '%s\n' 'capacity probe: invalid credential JSON (Syntax) private-shell-marker' >&2
    printf '%s\n' 'capacity probe: invalid provider timestamp (private-class-marker)' >&2
    exec #{Support.shell_quote(@cli)} "$@"
    """)

    File.chmod!(ssh, 0o700)
    File.chmod!(probe, 0o700)

    run = fn [command | args] ->
      {output, status} =
        System.cmd(command, args,
          env: [{"PATH", dir <> ":" <> System.fetch_env!("PATH")}],
          stderr_to_stdout: true
        )

      assert output ==
               ~s({"error":{"code":"CREDENTIAL_REJECTED"}}) <> "\n" <> @credential_warning <> "\n"

      {output, status}
    end

    target = %{host_config: %{ssh: "fixture-target"}, sh: run}

    log =
      capture_log(fn ->
        assert CapacityProbe.read(target, probe, :openai, credential) ==
                 {:error, %{code: "CREDENTIAL_REJECTED"}}
      end)

    assert log =~ @credential_warning
    assert length(:binary.matches(log, @credential_warning)) == 1
    refute log =~ credential
    refute log =~ "private-account-marker"
    refute log =~ "private-ssh-marker"
    refute log =~ "private-shell-marker"
    refute log =~ "private-class-marker"
  end

  @tag :tmp_dir
  test "the diagnostic filter preserves a command-not-found status", %{tmp_dir: dir} do
    target = %{host_config: %{ssh: nil}, sh: &Support.system_cmd_out/1}
    absent = Path.join(dir, "absent-command")

    assert CapacityProbe.read(target, absent, :openai, "unused") ==
             {:error, %{code: "CLI_MISSING"}}
  end

  defp malformed_credential(dir) do
    path = Path.join(dir, "private-credential-path")
    File.write!(path, "[private-account-marker]")
    path
  end

  test "only the normalized projection crosses the harness boundary" do
    response = %{
      sample: %{
        observedAt: 1000,
        accountId: "opaque-to-probe",
        raw: %{providerAccountId: "sensitive-fixture"},
        plan: "max",
        windows: [
          %{
            id: "five_hour",
            scope: "account",
            name: "Five hour",
            usedPercent: 0.25,
            resetsAt: nil,
            windowSeconds: 18_000
          }
        ],
        diagnostics: [],
        subscription: %{status: "active", observedAt: 1000, email: "sensitive-fixture"}
      }
    }

    assert {:ok, sample} = CapacityProbe.decode(JSON.encode!(response))

    assert Map.keys(sample) |> Enum.sort() == [
             :diagnostics,
             :observed_at,
             :plan,
             :subscription,
             :windows
           ]

    assert sample.plan == "max"
    assert [%{used_percent: 0.25, model: nil, resets_at: nil}] = sample.windows
    refute inspect(sample) =~ "sensitive-fixture"
  end

  test "profile hold survives the closed projection and blocks all provider reads" do
    alias Tightbeam.Capacity.ReadPolicy

    observed_at = 1_800_000_000_000

    assert {:ok, %{profile_hold: profile_hold, windows: [%{used_percent: 42}]}} =
             CapacityProbe.decode("""
             {"sample":{"observedAt":1800000000000,"windows":[{"id":"five_hour","name":"Five hour","scope":"account","usedPercent":42}],"diagnostics":[],"profileHold":{"code":"UPSTREAM_RATE_LIMITED","retryAfterSeconds":3600,"discarded":"private"}}}
             """)

    assert profile_hold == %{code: "UPSTREAM_RATE_LIMITED", retry_after_seconds: 3600}
    retry_at = ReadPolicy.retry_at(profile_hold, observed_at)
    entry = %{attempted_at: observed_at, retry_at: retry_at}
    assert ReadPolicy.action(entry, :background, observed_at + :timer.minutes(15)) == :held
    assert ReadPolicy.action(entry, :wait, observed_at + :timer.minutes(15)) == :held
    assert ReadPolicy.due_at(entry, observed_at) == observed_at + :timer.hours(1)
    assert ReadPolicy.action(entry, :wait, retry_at) == :wait
  end

  test "known rate limits preserve the delay and unknown output gets a fixed error" do
    assert {:error, %{code: "UPSTREAM_RATE_LIMITED", retry_after_seconds: 89}} =
             CapacityProbe.decode(
               ~s({"error":{"code":"UPSTREAM_RATE_LIMITED","retryAfterSeconds":89}})
             )

    assert {:error, %{code: "UPSTREAM_CONTRACT_CHANGED"}} =
             CapacityProbe.decode(~s({"error":{"code":"provider-private-output"}}))
  end
end
