defmodule Tightbeam.RailWrapperDiagnosticTest do
  use Tightbeam.TestCase, async: false

  import ExUnit.CaptureLog
  alias Tightbeam.{DB, EventLog, LiveBaseAdmission, RailScript, Schema}

  @real_wrapper Path.expand("../cli/target/release/tightbeam", __DIR__)
  @real_wrapper_missing if File.regular?(@real_wrapper),
                          do: false,
                          else: "real rail-exec binary missing; run cargo build --release in cli/"
  @lookalike "rail-exec/v1 child_input_undelivered delivery"

  setup do
    db = start_supervised!({DB, path: ":memory:", name: nil})
    :ok = Schema.ensure_all(db)

    base =
      System.tmp_dir!()
      |> LiveBaseAdmission.canonical!()
      |> Path.join("rail-wrapper-#{System.unique_integer([:positive])}")

    bin = Path.join(base, "bin")
    File.mkdir_p!(bin)
    on_exit(fn -> File.rm_rf!(base) end)
    %{db: db, base: base, wrapper: Path.join(bin, "tightbeam")}
  end

  @tag skip: @real_wrapper_missing
  test "a wrapper timeout logs its bounded cause without changing the recorded verdict", ctx do
    install_real_wrapper(ctx)

    log =
      capture_log(fn ->
        assert {:error, "script_timeout", "timeout"} =
                 run(ctx, "exec /bin/sleep 30", 500)
      end)

    assert log =~ "rail-exec wrapper diagnostic cause=child_deadline class=timeout"
    refute log =~ ctx.base
    assert_failure_event(ctx, "script_timeout", "timeout")
  end

  @tag skip: @real_wrapper_missing
  test "an undelivered input logs the wrapper's cause without logging the input", ctx do
    install_real_wrapper(ctx)
    private_input = String.duplicate("private-input-fixture", 32_768)

    log =
      capture_log(fn ->
        assert {:error, "script_error", "unreported"} =
                 run(ctx, "exit 0", 5_000, %{input: private_input})
      end)

    assert log =~ "rail-exec wrapper diagnostic cause=child_input_undelivered class=delivery"
    refute log =~ "private-input-fixture"
    refute log =~ ctx.base
    assert_failure_event(ctx, "script_error", "unreported")
  end

  test "an older wrapper without a diagnostic keeps the original result", ctx do
    install_wrapper(ctx, "IFS= read -r _input\nexit 20")

    log =
      capture_log(fn ->
        assert {:error, "script_timeout", "timeout"} = run(ctx, "exit 0", 500)
      end)

    refute log =~ "rail-exec wrapper diagnostic"
    refute log =~ "Rail wrapper diagnostic"
    assert_failure_event(ctx, "script_timeout", "timeout")
  end

  test "unknown wrapper records do not enter the log or event", ctx do
    install_wrapper(ctx, """
    IFS= read -r _input
    printf '%s\n' 'rail-exec/v1 unknown private-wrapper-fixture' > "$TIGHTBEAM_RAIL_EXEC_DIAGNOSTIC"
    exit 10
    """)

    log =
      capture_log(fn ->
        assert {:error, "script_error", "unreported"} = run(ctx, "exit 0", 500)
      end)

    refute log =~ "rail-exec wrapper diagnostic"
    refute log =~ "Rail wrapper diagnostic"
    refute log =~ "private-wrapper-fixture"
    assert_failure_event(ctx, "script_error", "unreported")
  end

  test "a diagnostic open failure logs only the I/O class and preserves the timeout", ctx do
    install_wrapper(ctx, """
    IFS= read -r _input
    ln -s "$TIGHTBEAM_RAIL_EXEC_DIAGNOSTIC" "$TIGHTBEAM_RAIL_EXEC_DIAGNOSTIC"
    printf '%s\n' 'private-wrapper-stderr' >&2
    exit 20
    """)

    log =
      capture_log(fn ->
        assert {:error, "script_timeout", "timeout"} = run(ctx, "exit 0", 500)
      end)

    assert log =~ "Rail wrapper diagnostic open failed (eloop)"
    refute log =~ ctx.base
    refute log =~ "private-wrapper-stderr"
    assert_failure_event(ctx, "script_timeout", "timeout")
  end

  @tag skip: @real_wrapper_missing
  test "a child's lookalike on stderr does not become a wrapper diagnostic", ctx do
    install_real_wrapper(ctx)

    source = """
    test -z "${TIGHTBEAM_RAIL_EXEC_DIAGNOSTIC+x}" || exit 8
    printf '%s\n' '#{@lookalike}' >&2
    exit 7
    """

    log =
      capture_log(fn ->
        assert {:error, "script_error", "error:7"} = run(ctx, source, 5_000)
      end)

    refute log =~ "rail-exec wrapper diagnostic"
    refute log =~ @lookalike
    assert_failure_event(ctx, "script_error", "error:7")
  end

  defp install_real_wrapper(ctx) do
    File.cp!(@real_wrapper, ctx.wrapper)
    File.chmod!(ctx.wrapper, 0o700)
  end

  defp install_wrapper(ctx, source) do
    File.write!(ctx.wrapper, "#!/bin/sh\n" <> source <> "\n")
    File.chmod!(ctx.wrapper, 0o700)
  end

  defp run(ctx, source, timeout, params \\ %{}) do
    rule = %{
      name: "fixture-rail",
      check: %{
        published_bytes: "#!/bin/sh\n" <> source <> "\n",
        timeout_ms: timeout,
        returns: ["pass"]
      }
    }

    call = %{verb: "post", origin: "process:fixture", principal: nil, params: params}
    RailScript.run(ctx.db, ctx.base, rule, call, nil)
  end

  defp assert_failure_event(ctx, reason, exit_class) do
    assert [%{kind: "rail_script", detail: detail}] = EventLog.lifecycle_events(ctx.db)
    assert %{"reason" => ^reason, "exit_class" => ^exit_class} = event = JSON.decode!(detail)

    assert Enum.sort(Map.keys(event)) ==
             ~w(duration_ms edge exit_class origin reason ref verb)

    assert Path.wildcard(Path.join([ctx.base, "rails", "scratch", "*"])) == []
  end
end
