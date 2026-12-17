defmodule Tightbeam.HarklightAccountIdentityTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{
    DB,
    HarklightFollows,
    HarklightIdentity,
    HarklightLifecycle,
    HarklightSend,
    HarklightWakes,
    Id,
    Model,
    Org,
    Placement
  }

  alias Tightbeam.DB.Txn

  setup do
    db = :"harklight_accounts_#{System.unique_integer([:positive])}"
    start_supervised!({DB, path: ":memory:", name: db})
    :ok = ensure_all_schemas(db)

    {:ok, _} =
      DB.query(
        db,
        "INSERT INTO users(userId,isAdmin,creationKind,createdAt) VALUES('owner',0,'admin_add',1)"
      )

    main =
      Org.create(db, %{
        session_key: Org.personal_session_key("owner"),
        display_name: "Main",
        kind: "main",
        owner_user_id: "owner",
        origin: "user:owner",
        archetype: "default",
        host: Placement.local_host_name(),
        harness: "codex",
        provider: "openai",
        model: Model.new("fable")
      })

    call = %{
      session_key: main.session_key,
      principal: {:session, main.session_key},
      transport_session_key: main.session_key,
      params: %{}
    }

    previous = Application.fetch_env(:tightbeam, :harklight_accounts)
    Application.put_env(:tightbeam, :harklight_accounts, %{"first" => %{}, "second" => %{}})

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:tightbeam, :harklight_accounts, value)
        :error -> Application.delete_env(:tightbeam, :harklight_accounts)
      end
    end)

    %{db: db, call: call, main: main}
  end

  test "late capture on a completed handle needs an exact end or own supersede", %{
    db: db,
    call: call
  } do
    first = pending(db, call, "first")
    second = pending(db, call, "second")
    assert %{state: "registered"} = bind(db, call, first)
    {encoded, 0} = committed(second)

    receipt =
      put_in(JSON.decode!(encoded)["response"], ["message", "via"], %{
        "kind" => "device",
        "id" => "device-2"
      })

    assert %{state: "registered"} =
             HarklightWakes.bind_send(
               db,
               call,
               second.op,
               second.payload,
               JSON.encode!(receipt),
               second.handle,
               "app:example",
               "i13"
             )

    envelope = %{
      "version" => 1,
      "account" => "second",
      "connectionId" => "device-2",
      "sessionHandle" => second.handle,
      "opId" => second.op,
      "senderId" => "app:example",
      "itemId" => "i13",
      "eventId" => "terminal:i13:superseded:1",
      "feedPosition" => "77",
      "requestRevision" => 1,
      "terminal" => %{"state" => "superseded", "at_ms" => 1}
    }

    capture = fn event ->
      HarklightWakes.receive_agent_event(
        db,
        %{call | params: %{origin_session: call.session_key, envelope: event}}
      )
    end

    # Same sender and item ID on another account must never qualify this handle.
    HarklightLifecycle.retract_committed(db, HarklightLifecycle.lookup(db, first.op), Id.uuid4())

    rows(db, "UPDATE harklight_wake_handles SET state='complete' WHERE handle=?1", [second.handle])

    assert %{code: "harklight_origin_unavailable"} = capture.(envelope)

    rows(
      db,
      """
      INSERT INTO harklight_follow_message_ends(senderId,messageId,handle,opId,replacementId,endedBySessionKey,endKind)
      VALUES('app:example','i13',?1,?2,'i14','another-session','superseded')
      """,
      [second.handle, Id.uuid4()]
    )

    assert %{code: "harklight_origin_unavailable"} = capture.(envelope)

    rows(db, "UPDATE harklight_follow_message_ends SET endedBySessionKey=?1 WHERE handle=?2", [
      call.session_key,
      second.handle
    ])

    rows(db, "UPDATE harklight_wake_handles SET state='unavailable' WHERE handle=?1", [
      second.handle
    ])

    assert %{code: "harklight_origin_unavailable"} = capture.(envelope)

    rows(db, "UPDATE harklight_wake_handles SET state='complete' WHERE handle=?1", [second.handle])

    assert %{code: "harklight_origin_unavailable"} =
             capture.(%{envelope | "terminal" => %{"state" => "expired"}})

    assert [] == rows(db, "SELECT eventId FROM harklight_agent_captures")
    assert %{accepted: true} = capture.(envelope)
    assert %{accepted: true} = capture.(envelope)
    assert %{code: "harklight_capture_conflict"} = capture.(%{envelope | "feedPosition" => "78"})

    assert [[saved]] =
             rows(db, "SELECT rawLine FROM harklight_wake_suppressed_entries WHERE handle=?1", [
               second.handle
             ])

    assert JSON.decode!(saved)["capture"] === envelope
    assert [] == rows(db, "SELECT wakeId FROM harklight_wake_deliveries")
  end

  test "Agent capture binds overlapping event and item IDs to each enrolled send", %{
    db: db,
    call: call
  } do
    event = "entry:overlap"
    raw = %{"kind" => "reply", "author" => "person", "entry_id" => "overlap", "text" => "Hello"}

    for account <- ["first", "second"] do
      record = pending(db, call, account)
      device = "device-" <> account

      envelope = %{
        "version" => 1,
        "connectionId" => device,
        "account" => account,
        "sessionHandle" => record.handle,
        "opId" => record.op,
        "senderId" => "app:example",
        "itemId" => "i13",
        "requestRevision" => nil,
        "eventId" => event,
        "feedPosition" => "763",
        "entry" => raw
      }

      receive_capture = fn changes ->
        HarklightWakes.receive_agent_event(db, %{
          principal: {:process, "harklight-capture"},
          transport_session_key: nil,
          params: %{origin_session: call.session_key, envelope: Map.merge(envelope, changes)}
        })
      end

      assert %{code: _} = receive_capture.(%{})
      {encoded, 0} = committed(record)

      response =
        JSON.decode!(encoded)["response"]
        |> put_in(["message", "via"], %{"kind" => "device", "id" => device})

      assert %{state: "registered"} =
               HarklightWakes.bind_send(
                 db,
                 call,
                 record.op,
                 record.payload,
                 JSON.encode!(response),
                 record.handle,
                 "app:example",
                 "i13"
               )

      assert %{code: _} = receive_capture.(%{"connectionId" => "wrong"})
      assert %{code: _} = receive_capture.(%{"account" => nil})
      assert %{accepted: true, event_id: ^event, connection_id: ^device} = receive_capture.(%{})
      assert %{accepted: true} = receive_capture.(%{})

      assert %{code: "harklight_capture_conflict"} =
               receive_capture.(%{"entry" => Map.put(raw, "text", "Changed")})

      assert [[1, line]] =
               rows(db, "SELECT feedCursor,rawLine FROM harklight_wake_entries WHERE handle=?1", [
                 record.handle
               ])

      assert JSON.decode!(line)["capture"] == envelope

      assert [[1]] =
               rows(db, "SELECT COUNT(*) FROM harklight_wake_deliveries WHERE handle=?1", [
                 record.handle
               ])
    end

    assert [[2]] =
             rows(db, "SELECT COUNT(*) FROM harklight_agent_captures WHERE eventId=?1", [event])
  end

  test "settlement and original-operation updates keep colliding account items independent", %{
    db: db,
    call: call,
    main: main
  } do
    first = pending(db, call, "first")
    assert %{state: "registered"} = bind(db, call, first)
    before = rows(db, "SELECT * FROM harklight_send_operations WHERE opId=?1", [first.op])
    second = pending(db, call, "second")
    assert HarklightLifecycle.lookup(db, second.op).handle == second.handle

    # Protocol-2 fixture follows the committed receipt shape captured by the
    # original-operation investigation; this tests Gateway persistence/routing.
    runner = fn args, account ->
      assert account == "second"
      assert args == ["retry", "--op-id", second.op, "--journal-id", "journal-second"]
      committed(second)
    end

    assert %{outcome: "committed", handle: handle, message_id: "i13"} =
             HarklightSend.settle(db, %{call | params: %{op_id: second.op}}, runner: runner)

    assert handle == second.handle
    assert rows(db, "SELECT * FROM harklight_send_operations WHERE opId=?1", [first.op]) == before

    assert Enum.sort(rows(db, "SELECT handle FROM harklight_wake_requests")) ==
             Enum.sort([[first.handle], [second.handle]])

    assert HarklightLifecycle.lookup(db, first.op).account == "first"
    assert HarklightLifecycle.lookup(db, second.op).account == "second"
    assert HarklightLifecycle.lookup(db, "i13", {:account, "first"}).op_id == first.op
    assert HarklightLifecycle.lookup(db, "i13", {:account, "second"}).op_id == second.op

    follower =
      Org.create(db, %{
        session_key: "agent:follower",
        display_name: "Follower",
        owner_user_id: "owner",
        origin: "user:owner",
        spawned_by: main.session_key,
        archetype: "default",
        host: Placement.local_host_name(),
        harness: "codex",
        provider: "openai",
        model: Model.new("fable")
      })

    follow = %{
      call
      | session_key: follower.session_key,
        principal: {:session, follower.session_key},
        transport_session_key: follower.session_key
    }

    for record <- [first, second] do
      assert %{outcome: "committed"} =
               HarklightFollows.follow(db, %{follow | params: %{message_id: record.op}})

      assert :ok = HarklightWakes.capture_line(db, record.handle, chat(record.handle, 1))
    end

    assert rows(db, "SELECT count(*) FROM harklight_wake_deliveries WHERE sessionKey=?1", [
             follower.session_key
           ]) == [[2]]

    update = fn
      ["journal-id"], account ->
        assert account == "second"
        {JSON.encode!(%{kind: "journal", journal_id: "journal-second"}), 0}

      [
        "progress",
        "--session",
        selected,
        "--request",
        "i13",
        "--percent",
        "20",
        "--stage",
        "Build",
        "--op-id",
        op
      ],
      account ->
        assert selected == second.handle
        assert account == "second"

        {JSON.encode!(%{
           kind: "committed",
           operation: "progress",
           op_id: op,
           response: %{message: %{item_id: "i13", revision: 2}}
         }), 0}
    end

    assert %{outcome: "committed", revision: 2} =
             HarklightSend.change_request(
               db,
               %{call | params: %{message_id: second.op, percent: 20, stage: "Build"}},
               "progress",
               runner: update
             )

    # Ending the second subscription/follow must leave the first active.
    retract = fn
      ["journal-id"], "second" ->
        {JSON.encode!(%{kind: "journal", journal_id: "journal-second"}), 0}

      ["retract", "--item-id", "i13", "--op-id", op], "second" ->
        {JSON.encode!(%{
           kind: "committed",
           operation: "retract",
           op_id: op,
           response: %{message: %{item_id: "i13", revision: 3}}
         }), 0}
    end

    assert %{outcome: "committed"} =
             HarklightSend.change_request(
               db,
               %{call | params: %{message_id: "i13", handle: second.handle}},
               "retract",
               runner: retract
             )

    assert rows(db, "SELECT handle,state FROM harklight_subscription_ends") == [
             [second.handle, "ended"]
           ]

    assert rows(db, "SELECT handle,state FROM harklight_wake_follows ORDER BY handle") ==
             Enum.sort([[first.handle, "open"], [second.handle, "ended"]])

    assert :ok = HarklightWakes.capture_line(db, first.handle, chat(first.handle, 2))

    assert rows(db, "SELECT count(*) FROM harklight_wake_deliveries WHERE sessionKey=?1", [
             follower.session_key
           ]) == [[3]]

    assert rows(db, "SELECT * FROM harklight_send_operations WHERE opId=?1", [first.op]) == before
  end

  test "bare selectors stay on the default connection even with older colliding accounts",
       %{db: db, call: call} do
    first = pending(db, call, "first")
    second = pending(db, call, "second")
    for record <- [first, second], do: assert(%{state: "registered"} = bind(db, call, record))
    first_before = rows(db, "SELECT * FROM harklight_send_operations WHERE opId=?1", [first.op])
    second_before = rows(db, "SELECT * FROM harklight_send_operations WHERE opId=?1", [second.op])

    # A saved change on a named connection cannot be mistaken for a default
    # operation, nor prevent that connection's own change from being prepared.
    named_change = Id.uuid4()

    assert %{state: "pending"} =
             HarklightWakes.prepare_change(
               db,
               call,
               named_change,
               "i13",
               "revise",
               [
                 "progress",
                 "--session",
                 first.handle,
                 "--request",
                 "i13",
                 "--percent",
                 "1",
                 "--stage",
                 "Pending",
                 "--op-id",
                 named_change
               ],
               %{
                 handle: first.handle,
                 account: "first",
                 item_id: "i13",
                 journal_id: "journal-first"
               }
             )

    assert HarklightLifecycle.lookup(db, "i13") == nil
    assert HarklightLifecycle.lookup_change(db, "i13") == nil
    assert HarklightLifecycle.lookup(db, first.op).account == "first"
    assert HarklightLifecycle.lookup(db, second.op).account == "second"

    assert %{outcome: "refused"} =
             HarklightFollows.follow(db, %{call | params: %{message_id: "i13"}})

    assert %{code: "harklight_message_unknown"} =
             HarklightWakes.retry_command(db, %{params: %{message_id: "i13"}})

    assert %{outcome: "refused"} =
             HarklightSend.settle(db, %{call | params: %{message_id: "i13"}},
               runner: fn _ -> flunk("named connection used for bare settlement") end
             )

    default = pending(db, call, nil)
    assert %{state: "registered"} = bind(db, call, default)
    assert HarklightLifecycle.lookup(db, "i13").op_id == default.op
    assert HarklightLifecycle.lookup(db, "i13", {:account, "first"}).op_id == first.op
    assert HarklightLifecycle.lookup(db, "i13", {:account, "second"}).op_id == second.op

    runner = fn
      ["journal-id"], nil ->
        {JSON.encode!(%{kind: "journal", journal_id: "journal-default"}), 0}

      ["show", "--item-id", "i13", "--op-id", op], nil ->
        {JSON.encode!(%{
           kind: "committed",
           operation: "show",
           op_id: op,
           response: %{item_id: "i13"}
         }), 0}

      [
        "progress",
        "--session",
        handle,
        "--request",
        "i13",
        "--percent",
        "20",
        "--stage",
        "Build",
        "--op-id",
        op
      ],
      nil ->
        assert handle == default.handle
        {JSON.encode!(%{kind: "outcome_unknown", op_id: op}), 7}

      ["retry", "--op-id", op, "--journal-id", "journal-default"], nil ->
        {JSON.encode!(%{
           kind: "committed",
           operation: "progress",
           op_id: op,
           response: %{message: %{item_id: "i13", revision: 2}}
         }), 0}

      ["retract", "--item-id", "i13", "--op-id", op], nil ->
        {JSON.encode!(%{
           kind: "committed",
           operation: "retract",
           op_id: op,
           response: %{message: %{item_id: "i13", revision: 3}}
         }), 0}
    end

    assert %{outcome: "committed"} =
             HarklightSend.show(db, %{call | params: %{message_id: "i13"}}, runner: runner)

    assert %{outcome: "outcome_unknown", op_id: change} =
             HarklightSend.change_request(
               db,
               %{call | params: %{message_id: "i13", percent: 20, stage: "Build"}},
               "progress",
               runner: runner
             )

    assert HarklightLifecycle.lookup_change(db, "i13").op_id == change

    assert %{outcome: "committed", handle: handle} =
             HarklightSend.settle(db, %{call | params: %{message_id: "i13"}}, runner: runner)

    assert handle == default.handle

    assert %{outcome: "committed", handle: followed} =
             HarklightFollows.follow(db, %{call | params: %{message_id: "i13"}})

    assert followed == default.handle

    assert %{results: [retry]} =
             HarklightWakes.retry_command(db, %{params: %{message_id: "i13"}})

    assert retry.handle == default.handle

    assert %{outcome: "committed", handle: retracted} =
             HarklightSend.change_request(db, %{call | params: %{message_id: "i13"}}, "retract",
               runner: runner
             )

    assert retracted == default.handle
    assert rows(db, "SELECT handle FROM harklight_subscription_ends") == [[default.handle]]

    assert rows(db, "SELECT * FROM harklight_send_operations WHERE opId=?1", [first.op]) ==
             first_before

    assert rows(db, "SELECT * FROM harklight_send_operations WHERE opId=?1", [second.op]) ==
             second_before

    assert HarklightLifecycle.lookup_change(db, "i13", HarklightLifecycle.lookup(db, first.op)).op_id ==
             named_change
  end

  test "an explicit account handle preserves the unrecorded-item route", %{db: db, call: call} do
    first = pending(db, call, "first")
    assert %{state: "registered"} = bind(db, call, first)
    original = rows(db, "SELECT * FROM harklight_send_operations WHERE opId=?1", [first.op])
    second = pending(db, call, "second")
    {encoded, 0} = committed(second)
    response = put_in(JSON.decode!(encoded)["response"], ["message", "item_id"], "i14")

    assert %{state: "registered"} =
             HarklightWakes.bind_send(
               db,
               call,
               second.op,
               second.payload,
               JSON.encode!(response),
               second.handle,
               "app:example",
               "i14"
             )

    # Even without a local item on the selected handle, its pending-change
    # lookup must not consult a different connection's outstanding operation.
    default = pending(db, call, nil)
    assert %{state: "registered"} = bind(db, call, default)
    default_change = Id.uuid4()

    assert %{state: "pending"} =
             HarklightWakes.prepare_change(
               db,
               call,
               default_change,
               "i13",
               "retract",
               ["retract", "--item-id", "i13", "--op-id", default_change],
               %{handle: default.handle, item_id: "i13", journal_id: "journal-default"}
             )

    runner = fn
      ["message-get", "--item-id", "i13"], "second" ->
        {JSON.encode!(%{
           message: %{item_id: "i13", session: second.handle, sender: "app:example", revision: 1}
         }), 0}

      ["journal-id"], "second" ->
        {JSON.encode!(%{kind: "journal", journal_id: "journal-second"}), 0}

      ["retract", "--item-id", "i13", "--op-id", op], "second" ->
        {JSON.encode!(%{
           kind: "committed",
           operation: "retract",
           op_id: op,
           response: %{message: %{item_id: "i13", revision: 2}}
         }), 0}
    end

    assert %{outcome: "committed", subscription_effect: "none"} =
             HarklightSend.change_request(
               db,
               %{call | params: %{message_id: "i13", handle: second.handle}},
               "retract",
               runner: runner
             )

    assert rows(db, "SELECT * FROM harklight_send_operations WHERE opId=?1", [first.op]) ==
             original

    assert rows(db, "SELECT * FROM harklight_subscription_ends") == []

    assert %{op_id: ^default_change, state: "pending"} =
             HarklightLifecycle.lookup_change(db, "i13")

    assert %{outcome: "refused", code: "harklight_session_mismatch"} =
             HarklightSend.change_request(
               db,
               %{call | params: %{message_id: first.op, handle: second.handle}},
               "retract",
               runner: fn _ -> flunk("contradicting original operation reached Agent") end
             )
  end

  test "item keys widen a stamped bridge and preserve already widened storage", %{
    db: db,
    call: call
  } do
    Application.put_env(:tightbeam, :harklight_item_id_capture, true)
    on_exit(fn -> Application.delete_env(:tightbeam, :harklight_item_id_capture) end)
    first = pending(db, call, "first")
    second = pending(db, call, "second")
    for record <- [first, second], do: assert(%{state: "registered"} = bind(db, call, record))

    {:ok, _} =
      DB.query(db, """
      CREATE TABLE harklight_item_ids (
        handle TEXT NOT NULL REFERENCES harklight_wake_handles(handle),
        senderId TEXT NOT NULL, messageId TEXT NOT NULL, itemId TEXT NOT NULL UNIQUE,
        PRIMARY KEY(handle,senderId,messageId));
      CREATE TABLE harklight_item_identity_migration(id INTEGER PRIMARY KEY CHECK(id=0));
      INSERT INTO harklight_item_identity_migration VALUES(0);
      """)

    {:ok, _} =
      DB.query(db, "INSERT INTO harklight_item_ids VALUES(?1,'app:example','legacy','i13')", [
        first.handle
      ])

    assert :ok = Tightbeam.HarklightItemIds.ensure_schema(db)

    {:ok, _} =
      DB.query(db, "INSERT INTO harklight_item_ids VALUES(?1,'app:example','legacy','i13')", [
        second.handle
      ])

    before = rows(db, "SELECT * FROM harklight_item_ids ORDER BY handle")

    schema =
      rows(
        db,
        "SELECT name,rootpage,sql FROM sqlite_schema WHERE tbl_name='harklight_item_ids' ORDER BY name"
      )

    {:ok, _} = DB.query(db, "DELETE FROM harklight_item_keys_v2")
    assert :ok = Tightbeam.HarklightItemIds.ensure_schema(db)

    assert schema ==
             rows(
               db,
               "SELECT name,rootpage,sql FROM sqlite_schema WHERE tbl_name='harklight_item_ids' ORDER BY name"
             )

    assert before == rows(db, "SELECT * FROM harklight_item_ids ORDER BY handle")
    assert :ok = Tightbeam.HarklightItemIds.ensure_schema(db)
  end

  test "already widened account storage is stamped without rebuilding", %{db: db, call: call} do
    first = pending(db, call, "first")
    second = pending(db, call, "second")
    for record <- [first, second], do: assert(%{state: "registered"} = bind(db, call, record))
    {:ok, _} = DB.query(db, "DELETE FROM harklight_account_keys_v2")

    before =
      rows(
        db,
        "SELECT name,rootpage,sql FROM sqlite_schema WHERE name LIKE 'harklight_%' ORDER BY name"
      )

    assert :ok = HarklightIdentity.ensure_schema(db)

    assert before ==
             rows(
               db,
               "SELECT name,rootpage,sql FROM sqlite_schema WHERE name LIKE 'harklight_%' ORDER BY name"
             )

    assert :ok = HarklightIdentity.ensure_schema(db)
    assert [[2]] = rows(db, "SELECT COUNT(*) FROM harklight_send_operations WHERE state='bound'")
  end

  for layout <- [:prebridge, :bridge] do
    test "identity migration preserves #{layout} rows and reopens idempotently", %{
      db: db,
      call: call
    } do
      first = pending(db, call, "first")
      assert %{state: "registered"} = bind(db, call, first)

      HarklightLifecycle.retract_committed(
        db,
        HarklightLifecycle.lookup(db, first.op),
        Id.uuid4()
      )

      tables =
        ~w(harklight_send_operations harklight_wake_requests harklight_subscription_ends harklight_follow_message_ends)

      before = Map.new(tables, &{&1, rows(db, "SELECT * FROM #{&1}")})

      # Recreate the exact predecessor key shapes without changing their data.
      {:ok, :ok} =
        DB.transaction(db, fn txn ->
          for table <- tl(tables) do
            # Both definitions have the same columns; this fixture changes only PK.
            [[ddl]] = Txn.q(txn, "SELECT sql FROM sqlite_master WHERE name=?1", [table])

            legacy =
              ddl
              |> String.replace(
                "PRIMARY KEY(handle,senderId,messageId)",
                "PRIMARY KEY(senderId,messageId)"
              )
              |> String.replace("CREATE TABLE \"#{table}\"", "CREATE TABLE #{table}_legacy")

            :ok = Txn.exec(txn, legacy)

            :ok =
              Txn.exec(
                txn,
                "INSERT INTO #{table}_legacy SELECT * FROM #{table}; DROP TABLE #{table}; ALTER TABLE #{table}_legacy RENAME TO #{table}"
              )
          end

          :ok =
            Txn.exec(
              txn,
              "DROP INDEX harklight_send_bound_request; CREATE UNIQUE INDEX harklight_send_bound_request ON harklight_send_operations(senderId,messageId); DELETE FROM harklight_account_keys_v2"
            )

          :ok
        end)

      if unquote(layout) == :bridge do
        {:ok, _} =
          DB.query(db, """
          CREATE TABLE harklight_identity_migration(id INTEGER PRIMARY KEY CHECK(id=0));
          INSERT INTO harklight_identity_migration VALUES(0);
          CREATE UNIQUE INDEX harklight_follow_message_ends_scoped
            ON harklight_follow_message_ends(handle,senderId,messageId);
          """)
      end

      {:ok, _} =
        DB.query(db, """
        CREATE TRIGGER reject_identity_commit BEFORE INSERT ON harklight_account_keys_v2
        BEGIN SELECT RAISE(ABORT,'interrupted identity migration'); END
        """)

      assert {:error, _} = HarklightIdentity.ensure_schema(db)
      for table <- tables, do: assert(rows(db, "SELECT * FROM #{table}") == before[table])

      assert [[old_index]] =
               rows(db, "SELECT sql FROM sqlite_master WHERE name='harklight_send_bound_request'")

      assert old_index =~ "ON harklight_send_operations(senderId,messageId)"
      {:ok, _} = DB.query(db, "DROP TRIGGER reject_identity_commit")
      assert :ok = HarklightIdentity.ensure_schema(db)
      assert :ok = HarklightIdentity.ensure_schema(db)
      assert :ok = HarklightWakes.ensure_schema(db)
      for table <- tables, do: assert(rows(db, "SELECT * FROM #{table}") == before[table])
      second = pending(db, call, "second")
      assert %{state: "registered"} = bind(db, call, second)
      assert rows(db, "PRAGMA foreign_key_check") == []
    end
  end

  @tag :tmp_dir
  test "real CLI selects default and named accounts for the same item through the gateway", %{
    db: db,
    call: call,
    main: main,
    tmp_dir: tmp
  } do
    binary = Path.expand("../cli/target/release/tightbeam", __DIR__)
    assert File.exists?(binary), "build the release CLI before running this integration test"
    default = pending(db, call, nil)
    named = pending(db, call, "second")
    for record <- [default, named], do: assert(%{state: "registered"} = bind(db, call, record))
    previous_default = Application.fetch_env(:tightbeam, :harklight_default_account)

    on_exit(fn ->
      case previous_default do
        {:ok, value} -> Application.put_env(:tightbeam, :harklight_default_account, value)
        :error -> Application.delete_env(:tightbeam, :harklight_default_account)
      end
    end)

    parent = self()

    runner = fn args, account ->
      command = hd(args)

      op =
        case Enum.find_index(args, &(&1 == "--op-id")) do
          nil -> nil
          index -> Enum.at(args, index + 1)
        end

      case command do
        "journal-id" ->
          {JSON.encode!(%{kind: "journal", journal_id: "item-account-journal"}), 0}

        "send" ->
          send(parent, {:item_command, command, account, op})
          value = fn flag -> Enum.at(args, Enum.find_index(args, &(&1 == flag)) + 1) end
          requested = value.("--session")
          handle = if requested == "new", do: Id.uuid4(), else: requested
          title = value.("--title")

          item =
            %{"New default" => "i21", "Existing handle" => "i22", "Explicit account" => "i23"}[
              title
            ]

          committed(%{
            op: op,
            handle: handle,
            item: item,
            prepared: %{
              sender: value.("--sender-id"),
              session: handle,
              message: %{title: title, message_type: "fyi"},
              files: [],
              supersedes: [],
              supersedes_local: []
            }
          })

        "progress" ->
          send(parent, {:item_command, command, account, op})
          {JSON.encode!(%{kind: "outcome_unknown", op_id: op}), 7}

        _ ->
          send(parent, {:item_command, command, account, op})
          operation = if command == "retry", do: "progress", else: command

          {JSON.encode!(%{
             kind: "committed",
             operation: operation,
             op_id: op,
             response: %{message: %{item_id: "i13", revision: 2}}
           }), 0}
      end
    end

    Tightbeam.Archetypes.load!(tmp)
    handlers = Tightbeam.Gateway.handlers(%{db: db, base_dir: tmp, harklight_send_runner: runner})
    Tightbeam.Rules.load!(tmp, Map.keys(handlers))

    opts =
      Tightbeam.Wire.Router.init(
        db: db,
        base_dir: tmp,
        handlers: handlers,
        cli_token: "tbc_item_account",
        session_status: fn _ -> nil end
      )

    server =
      start_supervised!(
        {Bandit,
         plug: {Tightbeam.Wire.Router, opts}, port: 0, ip: {127, 0, 0, 1}, startup_log: false}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)

    File.write!(
      Path.join(tmp, ".tightbeam-session"),
      JSON.encode!(%{
        url: "http://127.0.0.1:#{port}",
        token: main.cli_token,
        sessionKey: main.session_key
      })
    )

    run = fn args ->
      System.cmd(binary, args,
        cd: tmp,
        stderr_to_stdout: true,
        env: [
          {"TIGHTBEAM_URL", nil},
          {"TIGHTBEAM_TOKEN", nil},
          {"TIGHTBEAM_BASE_DIR", tmp},
          {"TIGHTBEAM_SESSION_DISCOVERY_ROOT", tmp}
        ]
      )
    end

    ok = fn args ->
      {output, status} = run.(args)
      assert status == 0, output
      JSON.decode!(output)
    end

    # The same numeric item remains owned and delivered on each saved route.
    for record <- [default, named] do
      assert :ok = HarklightWakes.capture_line(db, record.handle, chat(record.handle, 1))

      assert [[origin]] =
               rows(db, "SELECT sessionKey FROM harklight_wake_deliveries WHERE handle=?1", [
                 record.handle
               ])

      assert origin == main.session_key
    end

    listener = fn manager, handle, _ ->
      :ok = GenServer.call(manager, {:feed_ready, handle})
      send(parent, {:item_listener, handle})
      receive do: (:hold -> :ok)
    end

    start_supervised!({HarklightWakes, db: db, listener: listener, retry_delays: []})

    for {account, selection, record} <- [
          {nil, [], default},
          {"second", ["--account", "second"], named}
        ] do
      assert %{"outcome" => "committed"} =
               ok.(["harklight-show", "--message", "i13"] ++ selection)

      assert_receive {:item_command, "show", ^account, _}

      {unknown, status} =
        run.(
          ["harklight-progress", "--message", "i13", "--percent", "20", "--stage", "Build"] ++
            selection
        )

      assert status != 0, unknown
      assert unknown =~ "outcome_unknown"
      assert_receive {:item_command, "progress", ^account, op}

      if is_nil(account) do
        Application.put_env(:tightbeam, :harklight_default_account, "second")

        assert %{"outcome" => "committed"} = ok.(["harklight-show", "--message", "i13"])
        assert_receive {:item_command, "show", "second", _}

        assert %{"outcome" => "committed"} =
                 ok.(["harklight-show", "--message", "i13", "--ambient"])

        assert_receive {:item_command, "show", nil, _}

        {op_only, status} = run.(["harklight-settle", "--op-id", op])
        assert status != 0, op_only
        assert op_only =~ "harklight_operation_unknown"
        refute_receive {:item_command, "retry", _, ^op}

        {mismatch, status} = run.(["harklight-settle", "--message", "i404", "--op-id", op])
        assert status != 0, mismatch
        assert mismatch =~ "harklight_op_id_mismatch"
        refute_receive {:item_command, "retry", _, ^op}

        assert %{"outcome" => "committed"} =
                 ok.(["harklight-settle", "--message", "i13", "--op-id", op])

        Application.delete_env(:tightbeam, :harklight_default_account)
      else
        assert %{"outcome" => "committed"} =
                 ok.(["harklight-settle", "--message", record.op, "--op-id", op])
      end

      assert_receive {:item_command, "retry", ^account, ^op}

      assert %{"outcome" => "committed"} =
               ok.(
                 [
                   "harklight-revise",
                   "--message",
                   "i13",
                   "--base-revision",
                   "2",
                   "--title",
                   "Updated"
                 ] ++ selection
               )

      assert_receive {:item_command, "revise", ^account, _}
      assert %{"handle" => handle} = ok.(["harklight-follow", "--message", "i13"] ++ selection)
      assert handle == record.handle

      assert %{"results" => [%{"handle" => retried}]} =
               ok.(["harklight-retry", "--message", "i13"] ++ selection)

      assert retried == record.handle
      assert_receive {:item_listener, ^retried}, 2_000

      assert %{"outcome" => "committed"} =
               ok.(["harklight-retract", "--message", "i13"] ++ selection)

      assert_receive {:item_command, "retract", ^account, _}

      assert [["ended"]] =
               rows(db, "SELECT state FROM harklight_subscription_ends WHERE handle=?1", [
                 record.handle
               ])
    end

    Application.put_env(:tightbeam, :harklight_default_account, "second")
    assert %{"outcome" => "committed"} = ok.(["harklight-show", "--message", "i13"])
    assert_receive {:item_command, "show", "second", _}
    assert %{"outcome" => "committed"} = ok.(["harklight-show", "--message", default.op])
    assert_receive {:item_command, "show", nil, _}

    # The stand-in listener does not consume an Agent feed, so seed the
    # checkpoint an already-open conversation would have kept.
    assert [] =
             rows(db, "INSERT INTO harklight_feed_checkpoints(handle,rev) VALUES(?1,1)", [
               default.handle
             ])

    for {handle, title, options, account, item} <- [
          {"new", "New default", [], "second", "i21"},
          {default.handle, "Existing handle", [], nil, "i22"},
          {"new", "Explicit account", ["--account", "first"], "first", "i23"}
        ] do
      arguments = [
        "harklight-send",
        "--session",
        handle,
        "--sender-id",
        "app:example",
        "--title",
        title,
        "--type",
        "fyi"
      ]

      assert %{"outcome" => "committed"} = ok.(arguments ++ options)
      assert_receive {:item_command, "send", ^account, operation}
      assert %{account: ^account, message_id: ^item} = HarklightLifecycle.lookup(db, operation)
    end

    {mismatch, status} =
      run.([
        "harklight-send",
        "--session",
        default.handle,
        "--account",
        "second",
        "--sender-id",
        "app:example",
        "--title",
        "Wrong route",
        "--type",
        "fyi"
      ])

    assert status != 0, mismatch
    assert mismatch =~ "harklight_route_mismatch"
    refute_receive {:item_command, "send", _, _}

    Application.delete_env(:tightbeam, :harklight_default_account)
    assert %{"outcome" => "committed"} = ok.(["harklight-show", "--message", "i13"])
    assert_receive {:item_command, "show", nil, _}

    # Qualified operation/handle routes keep their saved account.
    ok.(["harklight-show", "--message", named.op, "--account", "first"])
    assert_receive {:item_command, "show", "second", _}

    # An organization credential cannot substitute for the active originating
    # session, even when it selects the correct named connection.
    File.rm!(Path.join(tmp, ".tightbeam-session"))

    {refused, status} =
      System.cmd(
        binary,
        ["harklight-show", "--message", "i13", "--account", "second", "--as-user", "owner"],
        cd: tmp,
        stderr_to_stdout: true,
        env: [
          {"TIGHTBEAM_URL", "http://127.0.0.1:#{port}"},
          {"TIGHTBEAM_TOKEN", "tbc_item_account"},
          {"TIGHTBEAM_BASE_DIR", tmp},
          {"TIGHTBEAM_SESSION_DISCOVERY_ROOT", tmp}
        ]
      )

    assert status != 0, refused
    assert refused =~ "harklight_origin_unavailable"
    refute_receive {:item_command, _, _, _}
  end

  @tag :tmp_dir
  test "ordinary users connect and select independent accounts without restarting the gateway", %{
    db: db,
    call: call,
    main: first_user,
    tmp_dir: tmp
  } do
    binary = Path.expand("../cli/target/release/tightbeam", __DIR__)
    assert File.exists?(binary), "build the release CLI before running this integration test"

    rows(
      db,
      "INSERT INTO users(userId,isAdmin,creationKind,createdAt) VALUES('reader',0,'admin_add',1)"
    )

    second_user =
      Org.create(db, %{
        session_key: Org.personal_session_key("reader"),
        display_name: "Reader",
        kind: "main",
        owner_user_id: "reader",
        origin: "user:reader",
        archetype: "default",
        host: Placement.local_host_name(),
        harness: "codex",
        provider: "openai",
        model: Model.new("fable")
      })

    fixture = """
    #!/bin/sh
    set -eu
    test "$1" = setup
    test "$2" = --server
    origin=$3
    mkdir -p "$HARKLIGHT_IDENTITY_DIR" "$HARKLIGHT_AGENT_STATE_DIR"
    printf '%s' "$origin" > "$HARKLIGHT_IDENTITY_DIR/fixture-origin"
    printf '{"event":"approval_required","url":"%s/fixture-approval"}\n' "$origin"
    while [ ! -f "$HARKLIGHT_IDENTITY_DIR/fixture-approved" ]; do sleep 0.2; done
    printf '{"event":"enrollment","state":"approved"}\n'
    """

    bin = Path.join(tmp, "bin")
    File.mkdir_p!(bin)
    File.ln_s!(binary, Path.join(bin, "tightbeam"))
    agent = Path.join(bin, "harklight-agent")
    File.write!(agent, fixture)
    File.chmod!(agent, 0o755)

    path = System.get_env("PATH")
    System.put_env("PATH", bin <> ":" <> path)
    on_exit(fn -> System.put_env("PATH", path) end)

    start_supervised!({Registry, keys: :unique, name: Tightbeam.LaneRegistry})
    start_supervised!({DynamicSupervisor, strategy: :one_for_one, name: Tightbeam.LaneSupervisor})

    self = self()

    runner = fn ["show" | args], account ->
      send(self, {:show_account, account})
      op_id = List.last(args)
      {JSON.encode!(%{kind: "committed", operation: "show", op_id: op_id, response: %{}}), 0}
    end

    Tightbeam.Archetypes.load!(tmp)
    handlers = Tightbeam.Gateway.handlers(%{db: db, base_dir: tmp, harklight_send_runner: runner})
    Tightbeam.Rules.load!(tmp, Map.keys(handlers))

    opts =
      Tightbeam.Wire.Router.init(
        db: db,
        base_dir: tmp,
        handlers: handlers,
        cli_token: "tbc_enrollment_test",
        session_status: fn _ -> nil end
      )

    server =
      start_supervised!(
        {Bandit,
         plug: {Tightbeam.Wire.Router, opts}, port: 0, ip: {127, 0, 0, 1}, startup_log: false}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)

    cli = fn user, arguments ->
      session_dir = Path.join(tmp, "session-" <> user.owner_user_id)
      File.mkdir_p!(session_dir)

      File.write!(
        Path.join(session_dir, ".tightbeam-session"),
        JSON.encode!(%{
          url: "http://127.0.0.1:#{port}",
          token: user.cli_token,
          sessionKey: user.session_key
        })
      )

      Port.open({:spawn_executable, binary}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        {:line, 4096},
        {:args, arguments},
        {:cd, session_dir},
        {:env,
         [
           {~c"TIGHTBEAM_URL", false},
           {~c"TIGHTBEAM_TOKEN", false},
           {~c"TIGHTBEAM_BASE_DIR", String.to_charlist(tmp)},
           {~c"TIGHTBEAM_SESSION_DISCOVERY_ROOT", String.to_charlist(session_dir)}
         ]}
      ])
    end

    {first_ref, second_ref} =
      for {user, server, options} <- [
            {first_user, "https://app.harklight.net", []},
            {second_user, "https://fixture.example", ["--server", "https://fixture.example"]}
          ] do
        command = cli.(user, ["harklight-connect", "first"] ++ options)

        assert_receive {^command,
                        {:data, {:eol, "Open this link to approve your Harklight connection:"}}},
                       10_000

        link = server <> "/fixture-approval"
        assert_receive {^command, {:data, {:eol, ^link}}}, 2_000

        conflict =
          cli.(user, ["harklight-connect", "first", "--server", "https://different.example"])

        assert_receive {^conflict, {:data, {:eol, error}}}, 2_000
        assert error =~ "harklight_enrollment_server_mismatch"
        assert error =~ server
        refute error =~ "fixture-approval"
        assert_receive {^conflict, {:exit_status, status}} when status != 0, 2_000

        assert [[reference]] =
                 rows(
                   db,
                   "SELECT connectionRef FROM harklight_user_accounts WHERE ownerUserId=?1",
                   [
                     user.owner_user_id
                   ]
                 )

        {:ok, env} = Tightbeam.HarklightUserAccounts.agent_env(reference, tmp)
        {"HARKLIGHT_IDENTITY_DIR", identity} = List.keyfind(env, "HARKLIGHT_IDENTITY_DIR", 0)
        assert File.read!(Path.join(identity, "fixture-origin")) == server
        File.touch!(Path.join(identity, "fixture-approved"))

        assert_receive {^command, {:data, {:eol, connected}}}, 10_000

        assert %{"state" => "connected", "account" => "first", "server" => ^server} =
                 JSON.decode!(connected)

        assert_receive {^command, {:exit_status, 0}}, 2_000

        retry = cli.(user, ["harklight-connect", "first", "--server", server <> "/"])
        assert_receive {^retry, {:data, {:eol, same_route}}}, 2_000
        assert %{"state" => "connected", "server" => ^server} = JSON.decode!(same_route)
        assert_receive {^retry, {:exit_status, 0}}, 2_000

        conflict =
          cli.(user, ["harklight-connect", "first", "--server", "https://different.example"])

        assert_receive {^conflict, {:data, {:eol, error}}}, 2_000
        assert error =~ "harklight_enrollment_server_mismatch"
        assert error =~ server
        assert_receive {^conflict, {:exit_status, status}} when status != 0, 2_000

        command = cli.(user, ["harklight-default", "user:first"])
        assert_receive {^command, {:exit_status, 0}}, 2_000
        reference
      end
      |> List.to_tuple()

    refute first_ref == second_ref

    private = pending(db, call, first_ref)
    assert %{state: "registered"} = bind(db, call, private)

    owner_show = cli.(first_user, ["harklight-show", "--message", private.op])
    assert_receive {:show_account, ^first_ref}, 2_000
    assert_receive {^owner_show, {:exit_status, 0}}, 2_000

    for args <- [
          ["harklight-show", "--message", private.op],
          ["harklight-settle", "--op-id", private.op],
          ["harklight-follow", "--handle", private.handle],
          ["harklight-retry", "--session", private.handle]
        ] do
      foreign = cli.(second_user, args)
      assert_receive {^foreign, {:data, {:eol, error}}}, 2_000
      assert error =~ "harklight_account_owner_mismatch"
      assert_receive {^foreign, {:exit_status, status}} when status != 0, 2_000
    end

    refute_received {:show_account, ^first_ref}

    for {user, reference} <- [{first_user, first_ref}, {second_user, second_ref}] do
      command = cli.(user, ["harklight-show", "--message", "i13"])
      assert_receive {:show_account, ^reference}, 2_000
      assert_receive {^command, {:exit_status, 0}}, 2_000
    end

    command = cli.(first_user, ["harklight-show", "--message", "i13", "--account", "first"])
    assert_receive {:show_account, "first"}, 2_000
    assert_receive {^command, {:exit_status, 0}}, 2_000

    prior_default = Application.fetch_env(:tightbeam, :harklight_default_account)
    Application.put_env(:tightbeam, :harklight_default_account, "second")

    on_exit(fn ->
      case prior_default do
        {:ok, value} -> Application.put_env(:tightbeam, :harklight_default_account, value)
        :error -> Application.delete_env(:tightbeam, :harklight_default_account)
      end
    end)

    command = cli.(first_user, ["harklight-default", "--clear"])
    assert_receive {^command, {:exit_status, 0}}, 2_000

    command = cli.(first_user, ["harklight-show", "--message", "i13"])
    assert_receive {:show_account, "second"}, 2_000
    assert_receive {^command, {:exit_status, 0}}, 2_000

    command = cli.(first_user, ["harklight-default", "--ambient"])
    assert_receive {^command, {:exit_status, 0}}, 2_000

    command = cli.(first_user, ["harklight-show", "--message", "i13"])
    assert_receive {:show_account, nil}, 2_000
    assert_receive {^command, {:exit_status, 0}}, 2_000
  end

  defp pending(db, call, account) do
    op = Id.uuid4()
    handle = Id.uuid4()

    prepared = %{
      "sender" => "app:example",
      "session" => handle,
      "message" => %{"title" => "Launch", "message_type" => "progress"},
      "files" => [],
      "supersedes" => [],
      "supersedes_local" => []
    }

    request = %{
      "protocol" => 2,
      "op_id" => op,
      "journal_id" => "journal-" <> (account || "default"),
      "session_handle" => handle,
      "prepared" => prepared,
      "message" => %{"message_id" => op, "sender_id" => "app:example", "title" => "Launch"},
      "supersedes_targets" => []
    }

    payload = JSON.encode!(%{"account" => account, "request" => request, "files" => []})
    assert %{state: "pending"} = HarklightWakes.prepare_send(db, call, op, payload)
    %{op: op, handle: handle, payload: payload, prepared: prepared}
  end

  defp bind(db, call, record) do
    {encoded, 0} = committed(record)
    result = JSON.encode!(JSON.decode!(encoded)["response"])

    HarklightWakes.bind_send(
      db,
      call,
      record.op,
      record.payload,
      result,
      record.handle,
      "app:example",
      "i13"
    )
  end

  defp committed(record) do
    item = Map.get(record, :item, "i13")

    {JSON.encode!(%{
       kind: "committed",
       operation: "send",
       op_id: record.op,
       request_id: record.op,
       item_id: item,
       session_handle: record.handle,
       prepared: record.prepared,
       response: %{
         rev: 1,
         message: %{item_id: item, sender: "app:example", session: record.handle, revision: 1}
       }
     }), 0}
  end

  defp rows(db, sql, params \\ []) do
    {:ok, rows} = DB.query(db, sql, params)
    rows
  end

  defp chat(handle, cursor) do
    JSON.encode!(%{
      kind: "event",
      session_handle: handle,
      event_id: to_string(cursor),
      feed_cursor: cursor,
      request: %{sender_id: "app:example", message_id: "i13"},
      request_revision: 1,
      delivered: false,
      acted: false,
      entry: %{kind: "discussion", author: "person", content: "Continue"}
    })
  end
end
