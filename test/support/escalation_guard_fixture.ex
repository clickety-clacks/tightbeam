defmodule Tightbeam.EscalationGuardFixture do
  @moduledoc false
  import ExUnit.Assertions
  alias Tightbeam.{DB, Devices, Escalation, Model, Org, Schema}
  alias Exqlite.Sqlite3

  def run(mode, base) do
    Tightbeam.Rules.load!(Path.join(System.tmp_dir!(), "guarded-escalation-empty-rules"), [])
    path = Path.join(base, "state.db")
    {:ok, db} = DB.start_link(path: path, name: nil, guard_inputs: [])

    try do
      :ok = Schema.ensure_all(db)
      :ok = DB.assert_base_admitted!(db, base)
      Devices.add_user(db, "carla", true)
      Tightbeam.TestSupport.OperatorAskFixture.ensure_work_item!(db, "carla")
      marker = File.read!(Path.join(base, "build-owner.json"))

      case mode do
        :visibility -> visibility(db, path)
        :integrity -> integrity(db, path)
      end

      assert File.read!(Path.join(base, "build-owner.json")) == marker
    after
      if Process.alive?(db), do: GenServer.stop(db)
    end
  end

  defp visibility(db, path) do
    raiser = session(db, "transaction-raiser", "carla")
    {:ok, reader} = Sqlite3.open(path, mode: :readonly)

    try do
      request =
        Escalation.operator_ask(db, operator_call(raiser, %{question: "transaction barrier?"}))

      assert {:ok, _} =
               DB.query(
                 db,
                 "INSERT INTO condition_facts (ts,kind,scope,origin) VALUES (?1,'unrelated','fixture','process:test')",
                 [System.system_time(:millisecond)]
               )

      parent = self()

      task =
        Task.async(fn ->
          hook =
            Tightbeam.TerminalStepFixture.block_at(
              :after_schedule,
              parent,
              :scheduled_uncommitted,
              :commit_terminal_ruling
            )

          Escalation.operator_rule(
            db,
            owner_operator_rule(request.id, %{decision: "accept"}, raiser.session_key),
            transaction_step_hook: hook
          )
        end)

      assert_receive {:scheduled_uncommitted, db_pid}, 2_000

      try do
        assert {:ok, [[0, 1]]} =
                 readonly_query(
                   reader,
                   "SELECT (SELECT COUNT(*) FROM wakes WHERE conditionScope=?1), (SELECT COUNT(*) FROM condition_facts WHERE scope=?1)",
                   [request.id]
                 )
      after
        send(db_pid, :commit_terminal_ruling)
      end

      ruled = Task.await(task)

      assert {:ok, [[cursor, "pending", "condition", fired_at]]} =
               DB.query(
                 db,
                 "SELECT conditionAfterId,state,firedBy,firedAt FROM wakes WHERE conditionKind='escalation-ruled' AND conditionScope=?1",
                 [request.id]
               )

      assert cursor < ruled.ruling_fact_id
      assert is_integer(fired_at)

      rollback =
        Escalation.operator_ask(db, operator_call(raiser, %{question: "transaction rollback?"}))

      assert_raise RuntimeError, "fixture after schedule", fn ->
        Escalation.operator_rule(
          db,
          owner_operator_rule(rollback.id, %{decision: "accept"}, raiser.session_key),
          transaction_step_hook:
            Tightbeam.TerminalStepFixture.raise_at(:after_schedule, "fixture after schedule")
        )
      end

      assert {:ok, [[0, 1]]} =
               DB.query(
                 db,
                 "SELECT (SELECT COUNT(*) FROM wakes WHERE conditionScope=?1), (SELECT COUNT(*) FROM condition_facts WHERE scope=?1)",
                 [rollback.id]
               )
    after
      :ok = Sqlite3.close(reader)
    end
  end

  defp integrity(first, path) do
    first_pid = first
    raiser = session(first, "evidence-restart", "carla")

    request =
      Escalation.operator_ask(first, operator_call(raiser, %{question: "evidence restart?"}))

    Escalation.operator_rule(
      first,
      owner_operator_rule(request.id, %{decision: "accept"}, raiser.session_key)
    )

    assert {:ok, _} =
             DB.query(
               first,
               "DELETE FROM lifecycle_events WHERE kind='decision_request_ruled' AND subject=?1",
               [request.id]
             )

    owner_call = %{origin: "user:carla", principal: {:user, "carla"}, params: %{}}

    assert %{partial: true, decision_requests: [], omissions: [_]} =
             Escalation.list(first, owner_call, "ruled")

    assert %{code: "decision_request_integrity_invalid"} =
             Escalation.get(first, owner_call, request.id)

    refute Escalation.consume(first, request.id)

    assert %{code: "decision_request_integrity_invalid"} =
             Escalation.operator_rule(
               first,
               owner_operator_rule(request.id, %{decision: "accept"}, raiser.session_key)
             )

    assert :ok = GenServer.stop(first_pid)

    {:ok, second_pid} = DB.start_link(path: path, name: nil, guard_inputs: [])
    second = second_pid

    try do
      assert :ok = Schema.ensure_all(second)

      assert %{code: "decision_request_integrity_invalid"} =
               Escalation.get(second, owner_call, request.id)

      assert %{partial: true, decision_requests: [], omissions: [_]} =
               Escalation.list(second, owner_call, "ruled")

      refute Escalation.consume(second, request.id)

      assert %{code: "decision_request_integrity_invalid"} =
               Escalation.operator_rule(
                 second,
                 owner_operator_rule(request.id, %{decision: "accept"}, raiser.session_key)
               )

      assert {:ok, [[1, "list", ~s(["rulingLifecycleEvent"])]]} =
               DB.query(
                 second,
                 "SELECT COUNT(*),MIN(firstSurface),MIN(failingFields) FROM decision_request_integrity_evidence WHERE requestId=?1",
                 [request.id]
               )
    after
      if Process.alive?(second_pid), do: GenServer.stop(second_pid)
    end
  end

  defp readonly_query(reader, sql, params) do
    {:ok, stmt} = Sqlite3.prepare(reader, sql)

    try do
      :ok = Sqlite3.bind(stmt, params)
      Sqlite3.fetch_all(reader, stmt)
    after
      :ok = Sqlite3.release(reader, stmt)
    end
  end

  defp session(db, name, owner) do
    Org.create(db, %{
      session_key: "agent:#{name}:app",
      display_name: name,
      owner_user_id: owner,
      origin: "user:#{owner}",
      archetype: "default",
      host: "testhost",
      harness: "claude",
      provider: "anthropic",
      model: Model.new("fable")
    })
  end

  defp operator_call(session, params) do
    %{
      verb: "operator-ask",
      origin: "agent:raiser",
      principal: {:session, session.session_key},
      transport_session_key: session.session_key,
      params:
        Map.merge(
          %{
            project: Tightbeam.TestSupport.OperatorAskFixture.project(),
            work_item_id: Tightbeam.TestSupport.OperatorAskFixture.work_item("carla")
          },
          params
        )
    }
  end

  defp owner_operator_rule(id, params, submitting_session_key) do
    %{
      verb: "operator-rule",
      origin: "user:carla",
      principal: {:user, "carla"},
      transport_session_key: submitting_session_key,
      params: Map.put(params, :request, id)
    }
  end
end
