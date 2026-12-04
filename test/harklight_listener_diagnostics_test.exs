defmodule Tightbeam.HarklightListenerDiagnosticsTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{DB, HarklightChild, HarklightFeedCustody, HarklightWakes}

  defmodule LogSignal do
    def log(%{msg: {:string, message}, meta: %{pid: pid}}, %{config: %{test: pid}}) do
      send(pid, {:diagnostic, IO.chardata_to_string(message)})
    end

    def log(%{msg: {:string, message}}, %{config: %{test: test, listener: listener}}) do
      message = IO.chardata_to_string(message)

      if String.starts_with?(message, listener), do: send(test, {:diagnostic, message})
    end

    def log(_event, _config), do: :ok
  end

  defmodule CallProbe do
    use GenServer

    def start_link({name, reply}), do: GenServer.start_link(__MODULE__, reply, name: name)

    @impl true
    def init(reply), do: {:ok, reply}

    @impl true
    def handle_call(request, from, reply) do
      case reply.(request, from) do
        :hold -> {:noreply, reply}
        result -> {:reply, result, reply}
      end
    end
  end

  setup do
    handler = __MODULE__
    :ok = :logger.add_handler(handler, LogSignal, %{level: :warning, config: %{test: self()}})
    on_exit(fn -> :logger.remove_handler(handler) end)
  end

  @tag :tmp_dir
  test "malformed stored custody retains its decoder class without the journal bytes", %{
    tmp_dir: directory
  } do
    handle = "private-custody-handle"
    canary = "private-custody-bytes"
    File.write!(intent_path(directory, handle), canary)

    assert {:error, :invalid_feed_custody} = HarklightFeedCustody.pending(directory, handle)
    assert_receive {:diagnostic, "Harklight feed custody decode failed (ArgumentError)"}

    File.write!(intent_path(directory, handle), :erlang.term_to_binary({:invalid_intent, canary}))

    assert {:error, :invalid_feed_custody} = HarklightFeedCustody.pending(directory, handle)
    assert_receive {:diagnostic, "Harklight feed custody decode failed (invalid_record_type)"}
  end

  @tag :tmp_dir
  test "failed custody cleanup reports only its class and keeps the original evidence", %{
    tmp_dir: directory
  } do
    handle = "private-custody-handle"
    evidence = {"private-custody-evidence", 123, true}
    intent = intent_path(directory, handle)
    temporary = intent <> ".tmp"
    File.mkdir!(temporary)
    assert {:error, cleanup_class} = File.rm(temporary)
    on_exit(fn -> HarklightFeedCustody.forget(directory, handle) end)

    HarklightFeedCustody.remember(directory, handle, evidence)
    assert :ok = HarklightFeedCustody.retry_write(directory, handle)

    expected = "Harklight feed custody temporary cleanup failed (#{cleanup_class})"
    assert_receive {:diagnostic, ^expected}
    assert {:ok, ^evidence} = HarklightFeedCustody.pending(directory, handle)
    refute File.exists?(intent)
  end

  test "invalid stored feed lines preserve the refusal and distinguish decoding from shape" do
    handle = "private-feed-handle"
    payload = "private-feed-payload"

    assert {:error, "invalid_listener_line"} =
             HarklightWakes.capture_line(nil, handle, "[" <> payload)

    assert_receive {:diagnostic, "Harklight stored feed decode failed (json_invalid_byte)."}

    assert {:error, "invalid_listener_line"} =
             HarklightWakes.capture_line(nil, handle, "[" <> JSON.encode!(payload) <> "]")

    assert_receive {:diagnostic, "Harklight stored feed decode failed (invalid_record_type)."}

    line = ~s({"#{payload}":"\\uD800\\u0000"})

    assert {:error, "invalid_listener_line"} = HarklightWakes.capture_line(nil, handle, line)

    assert_receive {:diagnostic,
                    "Harklight stored feed decode failed (json_unexpected_sequence)."}
  end

  test "retry by message preserves the refusal and records a nested SQLite failure" do
    db = start_supervised!({DB, path: ":memory:", name: nil})
    message_id = "private-retry-message"

    assert %{code: "harklight_retry_state_unavailable", message: message} =
             HarklightWakes.retry_command(db, %{params: %{message_id: message_id}})

    assert message == "could not resolve the selected message"

    assert_receive {:diagnostic,
                    "Harklight listener retry message lookup failed (sqlite_missing_table)."}
  end

  test "a manager killed during an explicit retry leaves eligibility undecidable" do
    parent = self()
    handle = "private-retry-handle"

    reply = fn
      {:query, "SELECT h.handle,h.sessionKey,h.state," <> _, [^handle]}, _ ->
        {:ok, [[handle, "private-retry-origin", "unavailable", nil]]}

      {:query, _, _}, _ ->
        {:ok, []}
    end

    db = start_supervised!({CallProbe, {nil, reply}}, id: :retry_db)

    hold_retry = fn {:retry_handle, ^handle}, _ ->
      send(parent, :retry_received)
      :hold
    end

    manager =
      start_supervised!(
        {CallProbe, {HarklightWakes, hold_retry}},
        id: :retry_manager,
        restart: :temporary
      )

    watch_diagnostic("Harklight listener retry call failed")
    retry = Task.async(fn -> HarklightWakes.retry_command(db, %{params: %{handle: handle}}) end)
    assert_receive :retry_received, 2_000
    Process.exit(manager, :kill)

    assert %{
             counts: %{failed: 1},
             results: [
               %{
                 outcome: "failed",
                 reason: "listener manager unavailable",
                 started_for: %{eligibility_undecidable: true}
               }
             ]
           } = Task.await(retry, 2_000)

    assert_receive {:diagnostic, "Harklight listener retry call failed (exit, killed)."}
  end

  test "a failed first-open read preserves the refusal and records the database cause" do
    db = start_supervised!({DB, path: ":memory:", name: nil})

    assert {:error, "harklight_send_unavailable"} =
             HarklightWakes.first_open_pending(db, "private-conversation-handle")

    assert_receive {:diagnostic,
                    "Harklight listener first-open lookup failed (sqlite_missing_table)."}
  end

  @tag :tmp_dir
  test "startup restore reports a failed read without admitting a listener", %{tmp_dir: directory} do
    db = start_supervised!({DB, path: ":memory:", name: nil})

    watch_diagnostic("Harklight listener restore read failed")

    manager = start_supervised!({HarklightWakes, db: db, feed_custody_dir: directory})

    assert_receive {:diagnostic,
                    "Harklight listener restore read failed (sqlite_missing_table)."},
                   2_000

    assert :sys.get_state(manager).workers == %{}
  end

  @tag :tmp_dir
  test "a restore task exit records the exception class and retries its read", %{
    tmp_dir: directory
  } do
    parent = self()
    private = "private-restore-failure"

    db =
      start_supervised!(
        {CallProbe,
         {nil,
          fn
            {:query, "SELECT h.handle," <> _, []}, from ->
              send(parent, {:restore_read, from})
              :hold

            {:query, _, _}, _ ->
              {:ok, []}
          end}}
      )

    watch_diagnostic("Harklight listener restore task failed")
    manager = start_supervised!({HarklightWakes, db: db, feed_custody_dir: directory})

    assert_receive {:restore_read, {reader, _}}, 2_000
    Process.exit(reader, {%ArgumentError{message: private}, [{__MODULE__, :read, [private], []}]})

    assert_receive {:diagnostic, "Harklight listener restore task failed (exit, ArgumentError)."},
                   2_000

    assert_receive {:restore_read, {retry_reader, _} = waiting_read}, 2_000
    assert reader != retry_reader
    GenServer.reply(waiting_read, {:ok, []})
    assert :sys.get_state(manager).workers == %{}
  end

  @tag :tmp_dir
  test "fenced terminal callbacks record only unreported failures without applying them", %{
    tmp_dir: directory
  } do
    db = start_supervised!({CallProbe, {nil, fn {:query, _, _}, _ -> {:ok, []} end}})
    watch_diagnostic("Harklight fenced listener finish failed")
    manager = start_supervised!({HarklightWakes, db: db, feed_custody_dir: directory})
    handle = "private-fenced-handle"

    send(manager, {:listener_start_failed, self(), handle, "cli_missing", false})
    assert_receive {:diagnostic, "Harklight fenced listener finish failed (cli_missing)."}

    for code <- ["transport_error", "timeout"] do
      status = {:harklight_failure, {"listener_stopped", code}, "listen", "private-output"}
      warning = "Harklight fenced listener finish failed (#{code})."

      assert :ok = GenServer.call(manager, {:finished, handle, status})
      assert_receive {:diagnostic, ^warning}
    end

    send(manager, {:listener_start_failed, self(), handle, "capture_unavailable", true})
    assert :ok = GenServer.call(manager, {:finished, handle, :complete})
    assert :ok = GenServer.call(manager, {:finished, handle, "listener_fenced"})

    assert %{failures: failures, pending_failures: pending, transport_failures: transport} =
             :sys.get_state(manager)

    assert failures == %{}
    assert pending == %{}
    assert transport == %{}
    refute_received {:diagnostic, _}
  end

  test "feed capture keeps its fallback when the checkpoint transaction fails" do
    db = start_supervised!({DB, path: ":memory:", name: nil})

    assert {:error, "capture_unavailable"} =
             HarklightWakes.capture_feed(db, "private-conversation-handle", 1, [], :baseline)

    assert_receive {:diagnostic, "Harklight listener feed capture failed (sqlite_missing_table)."}
  end

  test "event capture records the transaction cause without its frame" do
    db = start_supervised!({DB, path: ":memory:", name: nil})
    handle = "private-conversation-handle"

    event =
      JSON.encode!(%{
        kind: "event",
        session_handle: handle,
        event_id: "1",
        feed_cursor: 1,
        request: %{sender_id: "private-sender", message_id: "private-message"},
        entry: %{kind: "discussion", author: "person", body: "private-frame"}
      })

    assert {:error, "capture_unavailable"} = HarklightWakes.capture_line(db, handle, event)

    assert_receive {:diagnostic,
                    "Harklight listener event capture failed (sqlite_missing_table)."}
  end

  @tag :tmp_dir
  test "child helper launch and wait refusals record classes without the helper path", %{
    tmp_dir: directory
  } do
    options = [base_dir: directory, cli_path: Path.join(directory, "private-helper-path")]
    key = {"private-conversation-handle", :listener}

    assert {:error, {:child_launch, message}} =
             HarklightChild.open(key, "unused-agent", [], options)

    assert is_binary(message)

    assert_receive {:diagnostic, "Harklight child launch failed (ErlangError, enoent)."}

    assert {:error, {:child_exit_unconfirmed, message}} =
             HarklightChild.await_stopped(key, options)

    assert is_binary(message)

    assert_receive {:diagnostic, "Harklight child wait failed (ErlangError, enoent)."}
  end

  defp watch_diagnostic(prefix) do
    :ok =
      :logger.update_handler_config(__MODULE__, :config, %{
        test: self(),
        listener: prefix
      })
  end

  defp intent_path(directory, handle) do
    key = :crypto.hash(:sha256, handle) |> Base.encode16(case: :lower)
    Path.join(directory, key <> ".intent")
  end
end
