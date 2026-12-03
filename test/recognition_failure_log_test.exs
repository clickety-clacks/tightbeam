defmodule Tightbeam.RecognitionFailureLogTest do
  # Paths that recover from a failure without recording it as a failed attempt
  # still log why, with the same sanitised class and code as the attempt
  # record, and never the failure's message or values.
  use Tightbeam.TestCase, async: false

  alias Tightbeam.DB
  alias Tightbeam.Recognition.Failure
  alias Tightbeam.RecognitionScriptKind, as: Script

  @secret "secret-token-5e81d2"

  defmodule LogTap do
    @moduledoc false
    # Runs in the logging process, so a line is delivered before the call that
    # logged it returns.
    def log(%{msg: msg}, %{config: %{pid: pid}}), do: send(pid, {:logged, text(msg)})

    defp text({:string, chardata}), do: IO.chardata_to_string(chardata)
    defp text({:report, report}), do: inspect(report)
    defp text({format, args}), do: :io_lib.format(format, args) |> IO.chardata_to_string()
  end

  setup do
    db = start_supervised!({DB, path: ":memory:", name: nil})
    :ok = DB.execute(db, Script.schema())
    handler = :"recognition_failure_log_tap_#{System.unique_integer([:positive])}"
    :ok = :logger.add_handler(handler, LogTap, %{config: %{pid: self()}})
    on_exit(fn -> :logger.remove_handler(handler) end)
    %{db: db, retry: :sys.get_state(db).retry}
  end

  test "a failed first attempt of a closure says why", ctx do
    secret = @secret

    assert {:ok, :committed} =
             DB.transaction_then(ctx.db, fn _ -> :committed end, fn _txn, _result ->
               raise ArgumentError, "refused #{secret}"
             end)

    {:ok, [[id]]} = DB.query(ctx.db, "SELECT id FROM pending_recognition")
    log = logged()

    assert log =~
             "post-commit recognition failed; returning committed result; " <>
               "id=#{digest("ref", id)} class=ArgumentError code=#{Failure.digest("msg", "refused #{secret}")}"

    refute log =~ secret
  end

  test "a failed first attempt of a data row says why", ctx do
    {:ok, _} = DB.query(ctx.db, "UPDATE recognition_script SET outcome='raise-facts'")

    assert {:ok, %{mark: @secret}} =
             DB.transaction_then(ctx.db, fn _ -> %{mark: @secret} end, Script)

    {:ok, [[id]]} = DB.query(ctx.db, "SELECT id FROM pending_recognition")
    log = logged()

    assert log =~
             "post-commit recognition failed; returning committed result; " <>
               "id=#{digest("ref", id)} class=RuntimeError code=#{Failure.digest("msg", "scripted replay failure for #{@secret}")}"

    refute log =~ @secret
  end

  test "a row that cannot be deleted after its follow-up ran says why, twice", ctx do
    :ok =
      DB.execute(
        ctx.db,
        "CREATE TEMP TRIGGER refuse_delete BEFORE DELETE ON pending_recognition " <>
          "BEGIN SELECT RAISE(ABORT, 'refused #{@secret}'); END"
      )

    assert {:ok, :recognized} =
             DB.transaction_then(ctx.db, fn _ -> :committed end, fn _result -> :recognized end)

    {:ok, [[id]]} = DB.query(ctx.db, "SELECT id FROM pending_recognition")
    log = logged()

    assert log =~
             "pending recognition delete failed; retrying once; id=#{digest("ref", id)} class="

    assert log =~
             "pending recognition delete failed twice; it may replay; id=#{digest("ref", id)} class="

    refute log =~ @secret
  end

  test "a row kept for another build is logged and counted without its values", ctx do
    id = "row-#{@secret}"
    kind = "kind-#{@secret}"
    source = "source-#{@secret}"

    payload =
      JSON.encode!(%{"kind" => kind, "kindVersion" => 3, "source" => source, "facts" => %{}})

    {:ok, _} =
      DB.query(
        ctx.db,
        "INSERT INTO pending_recognition(id,version,payload,nextAt) VALUES(?1,2,?2,0)",
        [id, {:blob, payload}]
      )

    send(ctx.retry, :retry)
    :sys.get_state(ctx.retry)

    kept =
      "code=unknown-kind kind=#{digest("kind", kind)} kindVersion=3 source=#{digest("src", source)}"

    log = logged()
    assert log =~ "pending recognition kept for another build; id=#{digest("ref", id)} #{kept}"

    assert Enum.any?(
             Tightbeam.SchedulerMisses.health().recent,
             &(&1.record_id == "#{digest("ref", id)} kept: #{kept}")
           )

    refute log =~ @secret
    refute inspect(Tightbeam.SchedulerMisses.health().recent) =~ @secret
  end

  test "an overdue row is counted late by reference, without its values", ctx do
    id = "row-#{@secret}"
    kind = "kind-#{@secret}"

    payload =
      JSON.encode!(%{"kind" => kind, "kindVersion" => 1, "source" => @secret, "facts" => %{}})

    overdue_by = 5 * 60_000

    {:ok, _} =
      DB.query(
        ctx.db,
        "INSERT INTO pending_recognition(id,version,payload,nextAt) VALUES(?1,2,?2,?3)",
        [id, {:blob, payload}, System.system_time(:millisecond) - overdue_by]
      )

    before = Tightbeam.SchedulerMisses.health()
    send(ctx.retry, :check_misses)
    :sys.get_state(ctx.retry, 30_000)
    after_check = Tightbeam.SchedulerMisses.health()

    # Counted twice: once overdue, once kept for another build.
    assert after_check.by_loop.recognition - before.by_loop.recognition == 2
    recent = Enum.take(after_check.recent, 2)

    assert %{late_ms: late_ms} = Enum.find(recent, &(&1.record_id == digest("ref", id)))
    assert late_ms >= overdue_by
    assert Enum.any?(recent, &String.starts_with?(&1.record_id, digest("ref", id) <> " kept: "))
    refute inspect(recent) =~ @secret

    log = logged()
    assert log =~ "record=#{digest("ref", id)} late_ms="
    refute log =~ @secret

    # The row is kept for a build that knows its kind: deferred, nothing spent.
    assert {:ok, [[0, 0, next_at]]} =
             DB.query(
               ctx.db,
               "SELECT attempts,flagged,nextAt FROM pending_recognition WHERE id=?1",
               [id]
             )

    assert next_at > System.system_time(:millisecond)
  end

  # An opaque reference as diagnostics write it, computed here rather than by
  # the module under test.
  defp digest(prefix, value),
    do:
      "#{prefix}:" <>
        binary_part(Base.encode16(:crypto.hash(:sha256, value), case: :lower), 0, 16)

  defp logged(acc \\ []) do
    receive do
      {:logged, text} -> logged([text | acc])
    after
      0 -> acc |> Enum.reverse() |> Enum.join("\n")
    end
  end
end
