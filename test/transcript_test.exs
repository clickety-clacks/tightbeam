defmodule Tightbeam.TranscriptTest do
  @moduledoc """
  Proofs for spec transcript-verb-v1.

  Everything here is on OUR side of the ACP seam: SQL, ordering, the history
  barrier, authorization, the router's own refusals, and what Dispatch writes to
  `events.payload`. Rows are written directly where the test needs a shape
  production cannot be asked for on demand (equal and regressed timestamps, a
  pre-attribution-column turn); the schema/attribution proof also drives one
  REAL `Gateway.deliver_prompt/4` so the join is shown against a
  production-written message/turn pair, not only against staged rows.
  """
  use Tightbeam.TestCase, async: false
  alias Tightbeam.Model
  import Plug.Test
  import Plug.Conn

  alias Tightbeam.{
    ConnRegistry,
    DB,
    Dispatch,
    Gateway,
    Ledger,
    Org,
    Schema,
    Transcript
  }

  alias Tightbeam.Wire.Router

  @entry_keys ~w(id at role sender content attachments reply_to_message_id
                 turn_seq model context effort harness assignment_id job_ref)a

  defmodule LaneDoorbell do
    @moduledoc false
    use GenServer

    def start_link(parent),
      do: GenServer.start_link(__MODULE__, parent, name: Tightbeam.LaneManager)

    def init(parent), do: {:ok, parent}
    def handle_call({:ensure_lane, _key}, _from, parent), do: {:reply, :ok, parent}
    def handle_call(_other, _from, parent), do: {:reply, :ok, parent}
  end

  setup do
    db = :"transcript_db_#{System.unique_integer([:positive])}"
    start_supervised!({DB, path: ":memory:", name: db})

    :ok = Tightbeam.Schema.ensure_all(db)

    :ok =
      DB.execute(
        db,
        "INSERT INTO users (userId, isAdmin, createdAt) VALUES ('carla',0,1),('kay',0,1),('root',1,1)"
      )

    owned = session!(db, "owned", "carla", "Coder Session")
    foreign = session!(db, "foreign", "kay", "Kay Session")

    %{db: db, owned: owned, foreign: foreign}
  end

  test "filters precede limit, preserve seq paging, and use notice attribution", ctx do
    a = message!(ctx.db, "owned", "assistant", "a", timestamp: 1000)

    _ =
      message!(ctx.db, "owned", "user", "[from process:tightbeam] literal user text",
        timestamp: 2000
      )

    b = message!(ctx.db, "owned", "assistant", "b", timestamp: 3000)

    notice =
      message!(ctx.db, "owned", "user", "arbitrary notice content",
        sender: "process:tightbeam",
        timestamp: 4000
      )

    c = message!(ctx.db, "owned", "assistant", "c", timestamp: 5000)
    opts = %{session_key: "owned", roles: ["assistant"], limit: 2}
    page = read(ctx, opts)
    assert Enum.map(page.messages, & &1.id) == [b, c]
    assert page.has_more_before
    refute page.has_more_after
    older = read(ctx, Map.put(opts, :before, b))
    assert Enum.map(older.messages, & &1.id) == [a]
    refute older.has_more_before
    assert older.has_more_after
    forward = read(ctx, Map.put(opts, :after, a))
    assert Enum.map(forward.messages, & &1.id) == [b, c]
    assert read(ctx, Map.put(opts, :before, a)).messages == []
    # A filtered-out cursor can still anchor the matching history.
    assert Enum.map(read(ctx, Map.put(opts, :after, notice)).messages, & &1.id) == [c]
    users = read(ctx, %{session_key: "owned", roles: ["user"], no_notices: true, limit: 1})
    assert length(users.messages) == 1
    assert hd(users.messages).content == "[from process:tightbeam] literal user text"
    refute users.has_more_before
    refute users.has_more_after
    assert length(read(ctx, %{session_key: "owned", roles: ["user", "assistant"]}).messages) == 5
    assert length(read(ctx, %{session_key: "owned", no_notices: true}).messages) == 4
  end

  test "wire accepts transcript filters without changing the default response", ctx do
    _ = message!(ctx.db, "owned", "user", "notice", sender: "process:tightbeam")
    id = message!(ctx.db, "owned", "assistant", "reply")

    response =
      dispatch(router_opts(ctx), %{
        verb: "transcript",
        asUser: "carla",
        params: %{
          sessionKey: "owned",
          roles: ["assistant"],
          noNotices: true,
          since: "1d",
          limit: 1
        }
      })

    assert response.status == 200

    assert %{"result" => %{"messages" => [%{"id" => ^id}], "hasMoreBefore" => false}} =
             JSON.decode!(response.resp_body)
  end

  test "notice filter keeps mixed carriers and hides all-process carriers", ctx do
    ids =
      for {batch, senders} <- [
            {"mixed", ["process:tightbeam", "agent:coordinator"]},
            {"process", ["process:tightbeam"]}
          ] do
        wake = "wake-" <> batch

        {:ok, _} =
          DB.query(
            ctx.db,
            "INSERT INTO wakes(wakeId,sessionKey,origin,prompt,dueAt,createdAt) VALUES (?1,'owned','process:tightbeam','test',0,0)",
            [wake]
          )

        {:ok, _} =
          DB.query(
            ctx.db,
            "INSERT INTO notice_batches(batchId,recipientAddress,sessionKey,visibilityScope,policyRevision,state,dueAt,openedAt,deliveryWakeId) VALUES (?1,?1,'owned',?1,'test','open',0,0,?2)",
            [batch, wake]
          )

        for {sender, n} <- Enum.with_index(senders, 1) do
          member_wake = wake <> Integer.to_string(n)

          {:ok, _} =
            DB.query(
              ctx.db,
              "INSERT INTO wakes(wakeId,sessionKey,origin,prompt,dueAt,createdAt) VALUES (?1,'owned','process:tightbeam','test',0,0)",
              [member_wake]
            )

          {:ok, _} =
            DB.query(
              ctx.db,
              "INSERT INTO notice_batch_members(memberId,batchId,sourceWakeId,policyRef,recipientAddress,visibilityScope,publicationSeq,policyRevision,senderPrincipal,cause,class,payload,renderedBytes,state,addedAt) VALUES (?1,?2,?3,'test',?2,?2,?4,'test',?5,'test','fyi','test',1,'included',0)",
              [batch <> Integer.to_string(n), batch, member_wake, n, sender]
            )
        end

        id = message!(ctx.db, "owned", "user", "carrier", sender: "process:tightbeam")
        seq = turn!(ctx.db, "owned", id, [])
        {:ok, _} = DB.query(ctx.db, "UPDATE turns SET wakeId=?1 WHERE seq=?2", [wake, seq])
        id
      end

    page = read(ctx, %{session_key: "owned", no_notices: true, limit: 1})
    assert Enum.map(page.messages, & &1.id) == [hd(ids)]
    refute page.has_more_before
    refute page.has_more_after
  end

  test "since accepts ISO offsets and relative durations and refuses bad input", ctx do
    _ = message!(ctx.db, "owned", "assistant", "old", timestamp: 1000)
    fresh = message!(ctx.db, "owned", "assistant", "fresh")

    for since <- ["1970-01-01T01:00:02+01:00", "30m", "2h", "1d"] do
      page = read(ctx, %{session_key: "owned", since: since, limit: 1})
      assert Enum.map(page.messages, & &1.id) == [fresh]
      refute page.has_more_before
    end

    for since <- ["yesterday", "2026-11-25", "-2h", "2x", "99999999999999999d", 42] do
      assert %{code: "invalid", message: message} =
               read(ctx, %{session_key: "owned", since: since})

      assert message =~ "since"
    end

    assert %{code: "invalid"} = read(ctx, %{session_key: "owned", roles: ["bogus"]})
  end

  ## Proof 1 — tail default

  test "proof 1: no cursor returns the newest limit rows, oldest-first", ctx do
    ids = seed(ctx.db, "owned", 6)

    page = read(ctx, %{session_key: "owned", limit: 3})

    assert Enum.map(page.messages, & &1.id) == Enum.slice(ids, 3, 3)
    assert page.oldest_id == Enum.at(ids, 3)
    assert page.newest_id == Enum.at(ids, 5)
    assert page.session_key == "owned"
    assert page.display_name == "Coder Session"

    # A longer session has older rows; a tail already holds the newest visible end.
    assert page.has_more_before
    refute page.has_more_after
  end

  ## Proof 2 — paging

  test "proof 2: before walks strictly older, after strictly newer, and neither strands", ctx do
    ids = seed(ctx.db, "owned", 7)

    # Page the whole session backwards: every visible message exactly once.
    {visited, last_page} = walk_back(ctx, %{session_key: "owned", limit: 2}, [])
    assert visited == ids
    refute last_page.has_more_before

    # Every before page that has newer visible rows above it says so.
    first_back = read(ctx, %{session_key: "owned", limit: 2, before: Enum.at(ids, 6)})
    assert Enum.map(first_back.messages, & &1.id) == Enum.slice(ids, 4, 2)
    assert first_back.has_more_after
    assert first_back.has_more_before

    # After pages: true while rows remain, false once caught up.
    mid = read(ctx, %{session_key: "owned", limit: 2, after: Enum.at(ids, 0)})
    assert Enum.map(mid.messages, & &1.id) == Enum.slice(ids, 1, 2)
    assert mid.has_more_after

    caught_up = read(ctx, %{session_key: "owned", limit: 50, after: Enum.at(ids, 6)})
    assert caught_up.messages == []
    assert caught_up.oldest_id == nil
    assert caught_up.newest_id == nil
    refute caught_up.has_more_after
    assert caught_up.has_more_before

    # An empty catch-up must not strand: the caller keeps the id it PASSED, and
    # that retained id still yields the next row once one is appended.
    retained = Enum.at(ids, 6)
    [fresh] = seed(ctx.db, "owned", 1)
    resumed = read(ctx, %{session_key: "owned", limit: 50, after: retained})
    assert Enum.map(resumed.messages, & &1.id) == [fresh]
  end

  ## Proof 3 — seq ordering under hostile timestamps

  test "proof 3: equal and regressed timestamps still order by seq in every mode", ctx do
    # Timestamp order deliberately disagrees with seq order: an implementation
    # ordering by `timestamp` (or by the random `id`) cannot pass this.
    a = message!(ctx.db, "owned", "user", "alpha", timestamp: 500)
    b = message!(ctx.db, "owned", "user", "bravo", timestamp: 500)
    c = message!(ctx.db, "owned", "user", "charlie", timestamp: 100)
    d = message!(ctx.db, "owned", "user", "delta", timestamp: 400)
    ordered = [a, b, c, d]

    tail = read(ctx, %{session_key: "owned", limit: 50})
    assert Enum.map(tail.messages, & &1.id) == ordered

    assert Enum.map(read(ctx, %{session_key: "owned", before: d}).messages, & &1.id) ==
             [a, b, c]

    assert Enum.map(read(ctx, %{session_key: "owned", after: a}).messages, & &1.id) ==
             [b, c, d]

    # Paging across the hostile rows neither skips nor duplicates.
    {visited, _} = walk_back(ctx, %{session_key: "owned", limit: 2}, [])
    assert visited == ordered
  end

  ## Proof 4 — cursor refusal

  test "proof 4: a foreign or nonexistent cursor is one byte-identical not_found", ctx do
    seed(ctx.db, "owned", 2)
    [foreign_id] = seed(ctx.db, "foreign", 1)

    foreign = read(ctx, %{session_key: "owned", before: foreign_id})
    missing = read(ctx, %{session_key: "owned", before: "s_does_not_exist"})

    assert foreign == missing
    assert foreign.code == "not_found"

    # Neither body names the id, and neither degenerates into the tail.
    encoded = JSON.encode!(foreign)
    refute encoded =~ foreign_id
    refute encoded =~ "s_does_not_exist"
    refute Map.has_key?(foreign, :messages)

    assert read(ctx, %{session_key: "owned", after: foreign_id}) ==
             read(ctx, %{session_key: "owned", after: "s_does_not_exist"})
  end

  ## Proof 5 — the context boundary does not filter history

  test "proof 5: clearedThroughSeq leaves full history and paging flags visible", ctx do
    ids = seed(ctx.db, "owned", 4)
    page = read(ctx, %{session_key: "owned", limit: 2})
    held_oldest = page.oldest_id
    held_newest = page.newest_id

    # Advance the barrier THROUGH the held rows, then commit newer ones.
    clear_through!(ctx.db, "owned", held_newest)
    fresh = seed(ctx.db, "owned", 2)

    # The boundary remains a session value, but does not remove earlier rows.
    tail = read(ctx, %{session_key: "owned", limit: 50})
    assert Enum.map(tail.messages, & &1.id) == ids ++ fresh
    refute tail.has_more_before

    # A cursor before the boundary still pages through the earlier history.
    before_page = read(ctx, %{session_key: "owned", before: held_oldest})
    assert Enum.map(before_page.messages, & &1.id) == Enum.take(ids, 2)
    assert before_page.oldest_id == hd(ids)
    assert before_page.newest_id == List.last(Enum.take(ids, 2))
    refute before_page.has_more_before
    assert before_page.has_more_after

    after_page = read(ctx, %{session_key: "owned", after: held_newest})
    assert Enum.map(after_page.messages, & &1.id) == fresh
    refute after_page.has_more_after

    # hasMoreAfter is computed from rows still above the returned page.
    narrow = read(ctx, %{session_key: "owned", limit: 1, after: held_newest})
    assert Enum.map(narrow.messages, & &1.id) == [hd(fresh)]
    assert narrow.has_more_after

    # The rows held before the boundary remain in the visible set.
    assert length(ids) == 4

    # `--name` lastActivityAt reflects the latest message in full history.
    [candidate] = read(ctx, %{name: "Coder Session"}).candidates

    {:ok, [[visible_at]]} =
      DB.query(ctx.db, "SELECT timestamp FROM messages WHERE id = ?1", [List.last(fresh)])

    assert candidate.last_activity_at == visible_at
  end

  ## Proof 6 — name lookup

  test "proof 6: a name resolves to a candidate CHOICE, never to content", ctx do
    session!(ctx.db, "coder-two", "carla", "Coder Session Two")
    session!(ctx.db, "retired-one", "carla", "Retired Coder", state: "retired")
    session!(ctx.db, "literal", "carla", "100% Coverage")

    # Exact single match is STILL a one-row candidate list, never content.
    exact = read(ctx, %{name: "100% Coverage"})
    assert [%{session_key: "literal", display_name: "100% Coverage"}] = exact.candidates
    refute Map.has_key?(exact, :messages)

    # `%` in a stored name matches literally; `%` in the QUERY does not wildcard.
    assert Enum.map(read(ctx, %{name: "100%"}).candidates, & &1.session_key) == ["literal"]
    assert read(ctx, %{name: "100%Coverage"}).candidates == []

    # Partial, case-insensitive.
    partial = read(ctx, %{name: "coder"})

    assert Enum.sort(Enum.map(partial.candidates, & &1.session_key)) ==
             ["coder-two", "literal", "owned", "retired-one"] -- ["literal"]

    # Zero matches is an empty list, not an error.
    assert read(ctx, %{name: "no such session"}).candidates == []

    # Retired sessions participate and carry their state.
    assert Enum.find(partial.candidates, &(&1.session_key == "retired-one")).state == "retired"

    # Ordering: lastActivityAt DESC, then sessionKey ASC on a tie. All four have
    # no messages, so all four tie on their createdAt, seeded equal.
    assert Enum.map(partial.candidates, & &1.session_key) ==
             ["coder-two", "owned", "retired-one"]

    # A REGRESSED highest-visible-seq timestamp ranks the session lower even
    # though its newest message has the highest seq — best-effort display data,
    # not seq ordering. That is exactly why entries never order by timestamp.
    message!(ctx.db, "coder-two", "user", "recent", timestamp: 9_000)
    message!(ctx.db, "owned", "user", "regressed but newer seq", timestamp: 0)
    ranked = Enum.map(read(ctx, %{name: "coder"}).candidates, & &1.session_key)
    assert Enum.take(ranked, 2) == ["coder-two", "retired-one"]
    assert List.last(ranked) == "owned"

    # Both flags, and neither, are usage errors.
    assert %{code: "invalid"} = read(ctx, %{session_key: "owned", name: "Coder Session"})
    assert %{code: "invalid"} = read(ctx, %{})
    assert %{code: "invalid"} = read(ctx, %{session_key: "owned", before: "a", after: "b"})
  end

  ## Proof 7 — authorization and the wire non-target declaration

  test "proof 7: owner and admin read; everyone else gets one not_found", ctx do
    seed(ctx.db, "owned", 2)
    session!(ctx.db, "gone", "carla", "Gone Session", state: "retired")
    retired_ids = seed(ctx.db, "gone", 1)

    assert length(read(ctx, %{session_key: "owned"}).messages) == 2
    assert Enum.map(read(ctx, %{session_key: "gone"}).messages, & &1.id) == retired_ids

    admin = read(ctx, %{session_key: "owned"}, {:user, "root"})
    assert length(admin.messages) == 2

    # A session principal reads through its own session's owner.
    assert length(read(ctx, %{session_key: "owned"}, {:session, "owned"}).messages) == 2

    # Non-owner and unknown key are byte-identical.
    forbidden = read(ctx, %{session_key: "owned"}, {:user, "kay"})
    unknown = read(ctx, %{session_key: "no-such-session"}, {:user, "kay"})
    assert forbidden == unknown
    assert forbidden.code == "not_found"
    assert read(ctx, %{session_key: "owned"}, {:session, "foreign"}) == forbidden

    # `--name` cannot enumerate what the caller may not read.
    assert Enum.map(read(ctx, %{name: "Session"}, {:user, "kay"}).candidates, & &1.session_key) ==
             ["foreign"]
  end

  test "proof 7 (wire): transcript takes no typed target, and its event has a nil sessionKey",
       ctx do
    opts = router_opts(ctx)

    # The legitimate call: the key travels as a body PARAM, no typed target.
    ok =
      dispatch(opts, %{
        verb: "transcript",
        asUser: "carla",
        params: %{sessionKey: "owned"}
      })

    assert ok.status == 200
    assert %{"result" => %{"sessionKey" => "owned"}} = JSON.decode!(ok.resp_body)

    {:ok, [[event_session_key]]} =
      DB.query(
        ctx.db,
        "SELECT sessionKey FROM events WHERE verb = 'transcript' AND kind = 'verb'"
      )

    assert is_nil(event_session_key)

    # Every top-level targeting shape is refused BEFORE any lookup, with bytes
    # that cannot distinguish unknown from readable from forbidden.
    # Refusal is on the FIELD'S PRESENCE, not its value's type. The non-string
    # values below all reached a 200 with a verb event while the check filtered on
    # `is_binary/1` — a null-valued key is still a volunteered typed target.
    bodies = [
      %{verb: "transcript", asUser: "carla", sessionKey: "no-such-session"},
      %{verb: "transcript", asUser: "carla", sessionKey: "owned"},
      %{verb: "transcript", asUser: "carla", sessionKey: "foreign"},
      %{verb: "transcript", asUser: "carla", target: "owned"},
      %{verb: "transcript", asUser: "carla", sessionKey: "owned", role: "whatever"},
      %{verb: "transcript", asUser: "carla", userId: "carla"},
      %{verb: "transcript", asUser: "carla", role: "whatever"},
      # Null, and carrying otherwise-valid params so nothing else could refuse it.
      %{verb: "transcript", asUser: "carla", sessionKey: nil, params: %{sessionKey: "owned"}},
      %{verb: "transcript", asUser: "carla", target: nil, params: %{sessionKey: "owned"}},
      %{verb: "transcript", asUser: "carla", role: nil, params: %{sessionKey: "owned"}},
      %{verb: "transcript", asUser: "carla", userId: nil, params: %{sessionKey: "owned"}},
      # A number, a boolean and an object — the same gap as null.
      %{verb: "transcript", asUser: "carla", sessionKey: 42, params: %{sessionKey: "owned"}},
      %{verb: "transcript", asUser: "carla", sessionKey: true, params: %{sessionKey: "owned"}},
      %{
        verb: "transcript",
        asUser: "carla",
        sessionKey: %{key: "owned"},
        params: %{sessionKey: "owned"}
      }
    ]

    before_events = verb_event_count(ctx.db)
    responses = Enum.map(bodies, &dispatch(opts, &1))

    for response <- responses do
      assert response.status == 400
    end

    assert responses |> Enum.map(& &1.resp_body) |> Enum.uniq() |> length() == 1

    assert JSON.decode!(hd(responses).resp_body) == %{
             "error" => %{
               "code" => "invalid_message",
               "message" => "transcript takes no typed target"
             }
           }

    # None of them reached dispatch, so none emitted a verb event.
    assert verb_event_count(ctx.db) == before_events
  end

  ## Proof 8 — schema and attribution

  test "proof 8: entries match the pinned key set and carry their turn's attribution", ctx do
    start_supervised!({ConnRegistry, name: Tightbeam.ConnRegistry})
    start_supervised!({LaneDoorbell, self()})

    # A REAL production write: one transaction commits the echo and its turn.
    assert :appended =
             Gateway.deliver_prompt("owned", "user:carla", "the real prompt",
               db: ctx.db,
               client_message_id: "c_real"
             )

    {:ok, [[prompt_id, turn_seq]]} =
      DB.query(
        ctx.db,
        "SELECT m.id, t.seq FROM messages m JOIN turns t ON t.messageId = m.id WHERE m.sessionKey = 'owned'"
      )

    :ok =
      DB.execute(
        ctx.db,
        """
        UPDATE turns
        SET model='fable', thinkingLevel='high', modelContext='1m', harness='claude',
            assignmentId='asg_1', jobRef='wi_1'
        WHERE seq=#{turn_seq}
        """
      )

    reply_id =
      message!(ctx.db, "owned", "assistant", "the real reply",
        reply_to: prompt_id,
        sender: "tightbeam"
      )

    marker_id = message!(ctx.db, "owned", "assistant", "[context cleared]")

    page = read(ctx, %{session_key: "owned", limit: 50})
    assert Enum.map(page.messages, & &1.id) == [prompt_id, reply_id, marker_id]

    # EXACT key set — a missing or extra key fails.
    for entry <- page.messages do
      assert Enum.sort(Map.keys(entry)) == Enum.sort(@entry_keys)
    end

    [prompt, reply, marker] = page.messages

    # A `user` entry joins on turns.messageId = entry.id.
    assert prompt.role == "user"
    assert prompt.turn_seq == turn_seq
    assert prompt.model == "fable"
    assert prompt.context == "1m"
    assert prompt.effort == "high"
    assert prompt.harness == "claude"
    assert prompt.assignment_id == "asg_1"
    assert prompt.job_ref == "wi_1"

    # An `assistant` entry joins through its replyToMessageId.
    assert reply.role == "assistant"
    assert reply.sender == "tightbeam"
    assert reply.reply_to_message_id == prompt_id
    assert reply.turn_seq == turn_seq
    assert reply.assignment_id == "asg_1"

    # A marker message has no reply link, so no turn and null attribution.
    assert marker.reply_to_message_id == nil

    for field <- [:turn_seq, :model, :harness, :assignment_id, :job_ref] do
      assert Map.fetch!(marker, field) == nil
    end

    # A pre-attribution-column turn: the migration adds nullable columns with no
    # backfill, so its message carries a turnSeq but null assignmentId/jobRef.
    legacy_msg = message!(ctx.db, "owned", "user", "legacy prompt")

    legacy_seq =
      turn!(ctx.db, "owned", legacy_msg,
        model: "fable",
        effort: "high",
        context: "1m",
        harness: "claude"
      )

    legacy = Enum.find(read(ctx, %{session_key: "owned"}).messages, &(&1.id == legacy_msg))
    assert legacy.turn_seq == legacy_seq
    assert legacy.assignment_id == nil
    assert legacy.job_ref == nil
  end

  test "proof 8 (source): qualified enqueue_in_txn callers are enumerated and no enqueue/2 call" do
    # `turns.messageId` has no UNIQUE constraint, so the 0-or-1 join rests on
    # explicitly enumerating each production enqueue path.
    files = Path.wildcard("lib/**/*.ex")

    qualified =
      for file <- files,
          {ref, body} <- definitions(file),
          call <- enqueue_calls(body),
          do: {file, ref, call}

    assert Enum.filter(qualified, &(elem(&1, 2) == :enqueue_in_txn)) == [
             {"lib/tightbeam/delivery.ex", "enqueue_message_in_txn/9", :enqueue_in_txn},
             {"lib/tightbeam/wakes.ex", "redeliver_health_source_in_txn/3", :enqueue_in_txn}
           ]

    assert Enum.filter(qualified, &(elem(&1, 2) == :enqueue)) == []
  end

  test "turns_message_id boot preserves transcript rows and selects the named index", ctx do
    turns =
      for index <- 1..250 do
        prompt_id =
          message!(ctx.db, "owned", "user", "indexed prompt #{index}", sender: "user:carla")

        seq = turn!(ctx.db, "owned", prompt_id, model: "fable", harness: "claude")
        %{id: prompt_id, seq: seq}
      end

    reply_id =
      message!(ctx.db, "owned", "assistant", "reply to first prompt",
        reply_to: hd(turns).id,
        sender: "tightbeam"
      )

    [first_turn, last_turn] = [hd(turns).seq, List.last(turns).seq]

    {:ok, _} =
      DB.query(
        ctx.db,
        "UPDATE turns SET status='delivered',startedAt=1,endedAt=2 WHERE seq IN (?1,?2)",
        [first_turn, last_turn]
      )

    assert Enum.map(Ledger.unpublished_terminals(ctx.db), & &1.seq) == [first_turn, last_turn]

    expected_ids = Enum.map(turns, & &1.id) ++ [reply_id]
    indexed_before = read(ctx, %{session_key: "owned", limit: 500})
    assert Enum.map(indexed_before.messages, & &1.id) == expected_ids
    assert hd(indexed_before.messages).turn_seq == hd(turns).seq

    :ok = DB.execute(ctx.db, "DROP INDEX turns_message_id")
    without_index = read(ctx, %{session_key: "owned", limit: 500})
    assert without_index.messages == indexed_before.messages
    before_plan = transcript_join_plan(ctx.db)
    assert Enum.any?(before_plan, &String.contains?(&1, "SCAN t"))

    # Model a 0.1.8 database where the exact live-safe index was installed first.
    :ok = DB.execute(ctx.db, "CREATE INDEX IF NOT EXISTS turns_message_id ON turns(messageId)")
    :ok = Schema.ensure_all(ctx.db)

    with_index = read(ctx, %{session_key: "owned", limit: 500})
    assert with_index.messages == indexed_before.messages
    assert Enum.at(with_index.messages, -1).turn_seq == hd(turns).seq
    assert_indexed_transcript_plan(transcript_join_plan(ctx.db))
    assert Enum.map(Ledger.unpublished_terminals(ctx.db), & &1.seq) == [first_turn, last_turn]

    # A database without the early index also receives it through the normal
    # schema boot path, with all stored rows and transcript fields intact.
    :ok = DB.execute(ctx.db, "DROP INDEX turns_message_id")
    :ok = Schema.ensure_all(ctx.db)
    after_upgrade = read(ctx, %{session_key: "owned", limit: 500})
    assert after_upgrade.messages == indexed_before.messages
    assert_indexed_transcript_plan(transcript_join_plan(ctx.db))
    assert Enum.map(Ledger.unpublished_terminals(ctx.db), & &1.seq) == [first_turn, last_turn]

    assert {:ok, [[251]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM messages WHERE sessionKey='owned'")

    assert {:ok, [[250]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM turns WHERE sessionKey='owned'")
  end

  ## Proof 9 — limit

  test "proof 9: the default is 50 and an over-cap request is clamped", ctx do
    seed(ctx.db, "owned", 52)

    assert length(read(ctx, %{session_key: "owned"}).messages) == Transcript.default_limit()
    assert Transcript.default_limit() == 50

    # The clamp is observable in the returned count.
    seed(ctx.db, "owned", 500)
    clamped = read(ctx, %{session_key: "owned", limit: 5_000})
    assert length(clamped.messages) == Transcript.max_limit()
    assert Transcript.max_limit() == 500
  end

  ## Proof 10 — elision

  test "proof 10: a successful read is audited by identity and verb, never by content", ctx do
    body = "a distinctive body string only this row holds"
    message!(ctx.db, "owned", "user", body)

    params = %{session_key: "owned", limit: 10}
    assert {:ok, result} = dispatch_verb(ctx, params)
    assert Enum.any?(result.messages, &(&1.content == body))

    assert raw_payload(ctx.db, "verb") == "null"

    # The content that WAS returned appears nowhere in the audit row.
    refute raw_payload(ctx.db, "verb") =~ body

    {:ok, [[event_session_key]]} =
      DB.query(
        ctx.db,
        "SELECT sessionKey FROM events WHERE kind = 'verb' AND verb = 'transcript'"
      )

    assert is_nil(event_session_key)
  end

  test "proof 10 (denial): a denied transcript call keeps its un-elided error", ctx do
    assert {:error, %{code: "not_found"}} =
             dispatch_verb(ctx, %{session_key: "no-such-session"})

    raw = raw_payload(ctx.db, "denied")
    {decoded, _} = Code.eval_string(raw)
    assert decoded == %{code: "not_found", message: "session not found"}
    refute raw =~ "elided"
  end

  test "proof 10 (crash): a raise cannot carry the row it was holding into the payload", ctx do
    body = "a second distinctive body the crash must not leak"
    message!(ctx.db, "owned", "user", body)

    # The handler reads, then raises HOLDING the page. A MatchError renders
    # `inspect(term)`, so an un-elided crash row would write the content verbatim.
    handlers = %{
      "transcript" => fn call ->
        page = Transcript.read(ctx.db, call)
        raise MatchError, term: page
      end
    }

    call = %{
      verb: "transcript",
      origin: "user:carla",
      principal: {:user, "carla"},
      session_key: nil,
      params: %{session_key: "owned"}
    }

    assert {:error, returned} = Dispatch.dispatch(ctx.db, handlers, call)
    assert returned.code == "server_error"

    # The CALLER's error IS built with `Exception.message/1` and so DOES carry the
    # term the handler was holding. Asserted rather than glossed: elision governs
    # the audit row, not this value, and the caller has just passed authorization
    # for exactly these rows. A test that matched only on `code` here would read as
    # a guarantee that the returned error is content-free, which is not true.
    assert is_binary(returned.message)

    raw = raw_payload(ctx.db, "verb")
    assert {%{code: "server_error", crash: true, elided: true}, _} = Code.eval_string(raw)
    refute raw =~ "message:"
    refute raw =~ body
  end

  ## Helpers — reads

  defp read(ctx, params, principal \\ {:user, "carla"}) do
    Transcript.read(ctx.db, %{params: params, principal: principal})
  end

  defp walk_back(ctx, params, acc) do
    page = read(ctx, params)
    acc = Enum.map(page.messages, & &1.id) ++ acc

    if page.has_more_before do
      walk_back(ctx, Map.put(params, :before, page.oldest_id), acc)
    else
      {acc, page}
    end
  end

  ## Helpers — rows

  defp session!(db, key, owner, display_name, opts \\ []) do
    session =
      Org.create(db, %{
        session_key: key,
        display_name: display_name,
        owner_user_id: owner,
        origin: "user:#{owner}",
        archetype: "default",
        host: "testhost",
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable")
      })

    if opts[:state] == "retired" do
      {:ok, _} =
        DB.query(db, "UPDATE sessions SET state = 'retired' WHERE sessionKey = ?1", [key])
    end

    # Candidate ties are only meaningful against a fixed createdAt.
    {:ok, _} = DB.query(db, "UPDATE sessions SET createdAt = 1 WHERE sessionKey = ?1", [key])
    session
  end

  defp seed(db, session_key, count) do
    for index <- 1..count do
      message!(db, session_key, "user", "message #{System.unique_integer([:positive])}-#{index}")
    end
  end

  # Direct insert: the tests need control of `timestamp` (proof 3's equal and
  # regressed values) and of reply linkage, neither of which production exposes.
  defp message!(db, session_key, role, content, opts \\ []) do
    id = "s_" <> Tightbeam.Id.uuid4()

    {:ok, _} =
      DB.query(
        db,
        """
        INSERT INTO messages
          (id, sessionKey, role, content, timestamp, sender, replyToMessageId,
           llmVisibleMessageId, attachments)
        VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?1, '[]')
        """,
        [
          id,
          session_key,
          role,
          content,
          Keyword.get(opts, :timestamp, System.system_time(:millisecond)),
          Keyword.get(opts, :sender),
          Keyword.get(opts, :reply_to)
        ]
      )

    id
  end

  defp turn!(db, session_key, message_id, opts) do
    {:ok, _} =
      DB.query(
        db,
        """
        INSERT INTO turns (sessionKey, messageId, origin, prompt, model, thinkingLevel,
          modelContext, harness, createdAt)
        VALUES (?1, ?2, 'user:carla', 'legacy', ?3, ?5, ?6, ?4, 1)
        """,
        [session_key, message_id, opts[:model], opts[:harness], opts[:effort], opts[:context]]
      )

    {:ok, [[seq]]} =
      DB.query(db, "SELECT seq FROM turns WHERE messageId = ?1", [message_id])

    seq
  end

  defp transcript_join_plan(db) do
    {:ok, plan} =
      DB.query(
        db,
        """
        EXPLAIN QUERY PLAN
        SELECT m.id, m.timestamp, m.role, m.sender, m.content, m.attachments,
               m.replyToMessageId, t.seq, t.model, t.thinkingLevel, t.modelContext,
               t.harness, t.assignmentId, t.jobRef
        FROM messages AS m
        LEFT JOIN turns AS t
          ON t.messageId = CASE m.role WHEN 'user' THEN m.id ELSE m.replyToMessageId END
        WHERE m.sessionKey = ?1 AND m.seq > ?2
        ORDER BY m.seq DESC LIMIT ?3
        """,
        ["owned", 0, 500]
      )

    Enum.map(plan, &Enum.at(&1, 3))
  end

  defp assert_indexed_transcript_plan(plan) do
    assert Enum.any?(plan, fn detail ->
             String.contains?(detail, "SEARCH t") and
               String.contains?(detail, "turns_message_id")
           end)

    refute Enum.any?(plan, &String.contains?(&1, "SCAN t"))
  end

  defp clear_through!(db, session_key, message_id) do
    {:ok, [[seq]]} = DB.query(db, "SELECT seq FROM messages WHERE id = ?1", [message_id])

    {:ok, _} =
      DB.query(db, "UPDATE sessions SET clearedThroughSeq = ?2 WHERE sessionKey = ?1", [
        session_key,
        seq
      ])
  end

  ## Helpers — dispatch and wire

  defp dispatch_verb(ctx, params) do
    handlers = %{"transcript" => fn call -> Transcript.read(ctx.db, call) end}

    Dispatch.dispatch(ctx.db, handlers, %{
      verb: "transcript",
      origin: "user:carla",
      principal: {:user, "carla"},
      session_key: nil,
      params: params
    })
  end

  # `events.payload` is `inspect/1` output, not JSON (event_log.ex encode/1), so
  # the raw string is what a reader of the audit trail actually sees — and the
  # string is what "the content appears NOWHERE in the payload" is asserted over.
  defp raw_payload(db, kind) do
    {:ok, [[payload]]} =
      DB.query(db, "SELECT payload FROM events WHERE kind = ?1 AND verb = 'transcript'", [kind])

    payload
  end

  defp verb_event_count(db) do
    {:ok, [[count]]} = DB.query(db, "SELECT COUNT(*) FROM events WHERE verb = 'transcript'")
    count
  end

  defp router_opts(ctx) do
    [
      db: ctx.db,
      base_dir: System.tmp_dir!(),
      handlers: %{"transcript" => fn call -> Transcript.read(ctx.db, call) end},
      cli_token: "tbc_transcript",
      session_status: fn _ -> nil end
    ]
  end

  defp dispatch(opts, body) do
    conn(:post, "/agent/dispatch", JSON.encode!(body))
    |> put_req_header("authorization", "Bearer tbc_transcript")
    |> put_req_header("x-tightbeam-cli-version", Tightbeam.CliCompatibility.required_version())
    |> Router.call(Router.init(opts))
  end

  ## Helpers — source structure

  defp definitions(file) do
    ast = file |> File.read!() |> Code.string_to_quoted!()

    {_, found} =
      Macro.prewalk(ast, [], fn
        {kind, _meta, [head, body]} = node, acc when kind in [:def, :defp] ->
          {node, [{definition_ref(head), body} | acc]}

        node, acc ->
          {node, acc}
      end)

    found
  end

  defp definition_ref({:when, _, [head | _]}), do: definition_ref(head)
  defp definition_ref({name, _, args}) when is_list(args), do: "#{name}/#{length(args)}"
  defp definition_ref({name, _, nil}), do: "#{name}/0"

  # Only QUALIFIED calls — `Ledger.enqueue_in_txn(...)` — so the Ledger module's
  # own definitions and its internal wrapper call are not miscounted as new sinks.
  defp enqueue_calls(body) do
    {_, found} =
      Macro.prewalk(body, [], fn
        {{:., _, [{:__aliases__, _, aliases}, name]}, _, args} = node, acc
        when name in [:enqueue_in_txn, :enqueue] ->
          if List.last(aliases) == :Ledger and length(args) == 2,
            do: {node, [name | acc]},
            else: {node, acc}

        node, acc ->
          {node, acc}
      end)

    found
  end
end
