defmodule Tightbeam.DBHandoffTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.DB
  alias Tightbeam.DB.Txn

  defmodule Sink do
    use GenServer

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: opts[:name])
    def init(opts), do: {:ok, opts[:parent]}

    def handle_cast(message, parent) do
      send(parent, message)
      {:noreply, parent}
    end
  end

  test "handoffs follow forced interleaved commit order and run after commit" do
    db = :ordered_handoff_db
    sink = :ordered_handoff_sink
    parent = self()

    start_supervised!({DB, path: ":memory:", name: db})
    start_supervised!({Sink, name: sink, parent: parent})
    :ok = DB.execute(db, "CREATE TABLE ordered_handoffs (id INTEGER PRIMARY KEY)")

    first =
      Task.async(fn ->
        DB.transaction(db, fn txn ->
          Txn.q(txn, "INSERT INTO ordered_handoffs (id) VALUES (1)")
          Txn.handoff(txn, sink, {:committed, 1, db})
          send(parent, :first_inside)

          receive do
            :release_first -> :ok
          end

          :first
        end)
      end)

    assert_receive :first_inside
    db_pid = Process.whereis(db)
    :erlang.trace(db_pid, true, [:receive])

    second =
      Task.async(fn ->
        DB.transaction(db, fn txn ->
          Txn.q(txn, "INSERT INTO ordered_handoffs (id) VALUES (2)")
          Txn.handoff(txn, sink, {:committed, 2, db})
          :second
        end)
      end)

    assert_receive {:trace, ^db_pid, :receive, {:"$gen_call", _from, {:transaction, callback}}}

    assert is_function(callback, 1)

    assert {:ok, envelope, _original_callback} =
             Tightbeam.DBObservation.transaction_metadata(callback)

    assert envelope.operation == "db.transaction"
    assert envelope.effect_kind == "write"

    :erlang.trace(db_pid, false, [:receive])
    send(db_pid, :release_first)

    assert {:ok, :first} = Task.await(first)
    assert {:ok, :second} = Task.await(second)

    assert_receive {:committed, 1, ^db}
    assert {:ok, rows} = DB.query(db, "SELECT id FROM ordered_handoffs ORDER BY id")
    assert rows == [[1], [2]]
    assert_receive {:committed, 2, ^db}
  end

  test "a rollback discards its handoffs" do
    db = :rollback_handoff_db
    sink = :rollback_handoff_sink

    start_supervised!({DB, path: ":memory:", name: db})
    start_supervised!({Sink, name: sink, parent: self()})

    assert {:error, %RuntimeError{message: "rollback"}} =
             DB.transaction(db, fn txn ->
               Txn.handoff(txn, sink, :must_not_publish)
               raise "rollback"
             end)

    refute_receive :must_not_publish
  end

  for kind <- [:raise, :exit, :throw] do
    test "a callback #{kind} rolls back and keeps the owner available" do
      kind = unquote(kind)
      db = :callback_failure_db
      sink = :callback_failure_sink
      db_pid = start_supervised!({DB, path: ":memory:", name: db})
      start_supervised!({Sink, name: sink, parent: self()})
      :ok = DB.execute(db, "CREATE TABLE callback_effects (id INTEGER PRIMARY KEY)")

      assert {:error, failure} =
               DB.transaction(db, fn txn ->
                 Txn.q(txn, "INSERT INTO callback_effects (id) VALUES (1)")
                 Txn.handoff(txn, sink, :must_not_publish)

                 case kind do
                   :raise -> raise "callback failure"
                   :exit -> exit(:callback_failure)
                   :throw -> throw(:callback_failure)
                 end
               end)

      case kind do
        :raise ->
          assert %RuntimeError{message: "callback failure"} = failure

        kind ->
          assert %DB.CallbackFailure{kind: ^kind, diagnostic: diagnostic} = failure
          assert diagnostic["phase"] == "callback"
          assert diagnostic["cause"]["kind"] == Atom.to_string(kind)

          assert diagnostic["cause"]["reason"] == %{
                   "$type" => "atom",
                   "value" => "callback_failure"
                 }
      end

      assert Process.whereis(db) == db_pid
      assert {:ok, []} = DB.query(db, "SELECT id FROM callback_effects")

      assert {:ok, {:error, :domain_result}} =
               DB.transaction(db, fn txn ->
                 Txn.q(txn, "INSERT INTO callback_effects (id) VALUES (1)")
                 Txn.handoff(txn, sink, :committed)
                 {:error, :domain_result}
               end)

      assert {:ok, [[1]]} = DB.query(db, "SELECT id FROM callback_effects")
      assert_receive :committed
      refute_received :must_not_publish
    end
  end
end
