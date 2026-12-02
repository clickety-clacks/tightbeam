defmodule Tightbeam.ColdHistoryReaderTest do
  @moduledoc """
  Reader stage of the cold-history archive. There is no archive writer in the
  product: `Tightbeam.ColdHistoryFixture` produces the state a future
  archiver would leave. Synthetic data only, file-backed scratch bases.
  """
  use Tightbeam.TestCase, async: false
  import Plug.Test
  import Plug.Conn

  alias Tightbeam.{
    ColdHistory,
    ColdHistoryFixture,
    DB,
    Model,
    Org,
    Projection,
    StateResources,
    ToolCalls,
    Transcript,
    TurnEvents
  }

  alias Tightbeam.Firehose.Hub
  alias Tightbeam.Wire.Router

  setup do
    root = Path.join(System.tmp_dir!(), "cold-reader-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    Application.put_env(:tightbeam, :cold_history_root, Path.join(root, "archive"))
    ColdHistory.drop_cache()

    on_exit(fn ->
      for k <-
            ~w(cold_history_root cold_history_test_read_delay_ms cold_history_read_timeout_ms cold_history_degraded_ms)a,
          do: Application.delete_env(:tightbeam, k)

      ColdHistory.drop_cache()
    end)

    prepared =
      Tightbeam.GuardRuntimeFixture.prepare!(Path.join(root, "base"), "schema_shape_runtime.exs")

    db = :"cold_reader_#{System.unique_integer([:positive])}"

    opts = [
      path: Path.join(prepared.base, "state.db"),
      name: db,
      guard_inputs: [],
      payload_root: prepared.payload
    ]

    start_supervised!(Supervisor.child_spec({DB, opts}, id: :primary))
    start_supervised!({Hub, name: Hub})
    :ok = Tightbeam.TestCase.ensure_all_schemas(db)

    {:ok, _} =
      DB.query(
        db,
        "INSERT INTO users (userId, isAdmin, createdAt) VALUES ('flynn',0,1),('kay',0,1),('root',1,1)"
      )

    %{db: db, db_opts: opts, root: root}
  end

  describe "no archive" do
    test "reads are unchanged and placeholder-shaped text is plain content", ctx do
      session!(ctx.db, "plain", "flynn")
      seed!(ctx.db, "plain", 4, 1)
      literal = ~s({"tbCold":"v1","seg":"cs_00000000000000000000000000000000"})
      id = message!(ctx.db, "plain", "user", literal)
      assert Projection.get(ctx.db, id).content == literal
      assert StateResources.query_message(ctx.db, id).content == literal
      assert Enum.any?(transcript(ctx.db, "plain").messages, &(&1.content == literal))
      {:ok, [[0]]} = DB.query(ctx.db, "SELECT count(*) FROM cold_history_members")
      refute File.exists?(ColdHistory.root())
    end

    test "the reader schema is stamped once and re-validated at every boot", ctx do
      {:ok, [[0, "cold-history-reader-v1"]]} =
        DB.query(ctx.db, "SELECT id, shape FROM cold_history_reader_migration")

      :ok = Tightbeam.TestCase.ensure_all_schemas(ctx.db)

      case System.get_env("COLD_READER_EXPORT") do
        nil ->
          :ok

        dir ->
          File.mkdir_p!(dir)
          out = Path.join(dir, "reader-stage-empty.db")
          File.rm(out)
          {:ok, _} = DB.query(ctx.db, "VACUUM INTO ?1", [out])
      end

      :ok = DB.execute(ctx.db, "DROP TRIGGER cold_history_no_reactivation")

      assert_raise Tightbeam.Schema.ShapeError, ~r/missing_cold_history_guard/, fn ->
        ColdHistory.ensure_schema(ctx.db)
      end
    end

    test "the archiver stage's turn-event guard is an accepted shape across restart", ctx do
      :ok =
        DB.execute(
          ctx.db,
          "DROP TRIGGER turn_events_no_update; " <>
            ColdHistory.turn_event_update_guard_sql() <> ";"
        )

      stop_supervised!(:primary)
      start_supervised!(Supervisor.child_spec({DB, ctx.db_opts}, id: :primary))
      assert :ok = Tightbeam.TestCase.ensure_all_schemas(ctx.db)
    end
  end

  describe "archived session" do
    setup ctx do
      session!(ctx.db, "old", "flynn")
      session!(ctx.db, "live", "flynn")
      seed!(ctx.db, "old", 30, 2)
      seed!(ctx.db, "live", 8, 3)
      retire!(ctx.db, "old")
      before = snapshot(ctx.db, "old")
      live_before = snapshot(ctx.db, "live")
      segment = ColdHistoryFixture.archive!(ctx.db, "old")

      {:ok, [[mid]]} =
        DB.query(ctx.db, "SELECT id FROM messages WHERE sessionKey='old' ORDER BY seq LIMIT 1")

      {:ok, [[tid]]} =
        DB.query(ctx.db, "SELECT id FROM tool_calls WHERE sessionKey='old' LIMIT 1")

      Map.merge(ctx, %{
        before: before,
        live_before: live_before,
        segment: segment,
        mid: mid,
        tid: tid
      })
    end

    test "every read path is byte-identical to before archiving", ctx do
      {:ok, [[placeholder]]} =
        DB.query(ctx.db, "SELECT content FROM messages WHERE id=?1", [ctx.mid])

      assert placeholder =~ ~s("tbCold")
      after_ = snapshot(ctx.db, "old")
      assert after_.digest == ctx.before.digest
      assert after_.json_digest == ctx.before.json_digest
      assert snapshot(ctx.db, "live").digest == ctx.live_before.digest
    end

    test "absent drive: clear error on every surface, automatic recovery", ctx do
      File.rename!(ColdHistory.root(), ColdHistory.root() <> ".unplugged")
      ColdHistory.drop_cache()

      assert_raise ColdHistory.Unavailable, ~r/archive_root_unavailable/, fn ->
        Projection.get(ctx.db, ctx.mid)
      end

      assert %{code: "history_archive_unavailable"} = transcript(ctx.db, "old")

      response =
        dispatch(ctx, %{verb: "transcript", asUser: "flynn", params: %{sessionKey: "old"}})

      assert response.status == 503

      assert %{"error" => %{"code" => "history_archive_unavailable"}} =
               JSON.decode!(response.resp_body)

      # Another owner is refused exactly as for a session that does not exist.
      assert transcript(ctx.db, "old", "kay") == transcript(ctx.db, "no-such-session", "kay")

      File.rename!(ColdHistory.root() <> ".unplugged", ColdHistory.root())
      Process.sleep(1_100)
      assert snapshot(ctx.db, "old").digest == ctx.before.digest
    end

    test "empty mount point and a different disk at the same path are never read", ctx do
      root = ColdHistory.root()
      File.rename!(root, root <> ".real")
      File.mkdir_p!(root)
      ColdHistory.drop_cache()

      assert_raise ColdHistory.Unavailable, ~r/archive_root_unavailable/, fn ->
        Projection.get(ctx.db, ctx.mid)
      end

      File.rm_rf!(root)
      File.cp_r!(root <> ".real", root)

      File.write!(
        Path.join(root, ColdHistory.marker_file()),
        JSON.encode!(%{format: "tbcold-root-v1", markerId: "cr_other"})
      )

      ColdHistory.drop_cache()

      assert_raise ColdHistory.Unavailable, ~r/archive_root_mismatch/, fn ->
        Projection.get(ctx.db, ctx.mid)
      end

      # Marker swapped while handles are cached: the recheck drops them.
      File.rm_rf!(root)
      File.rename!(root <> ".real", root)
      ColdHistory.drop_cache()
      assert is_binary(Projection.get(ctx.db, ctx.mid).content)
      original = File.read!(Path.join(root, ColdHistory.marker_file()))

      File.write!(
        Path.join(root, ColdHistory.marker_file()),
        JSON.encode!(%{format: "tbcold-root-v1", markerId: "cr_swapped"})
      )

      Process.sleep(1_100)

      assert_raise ColdHistory.Unavailable, ~r/archive_root_mismatch/, fn ->
        Projection.get(ctx.db, ctx.mid)
      end

      File.write!(Path.join(root, ColdHistory.marker_file()), original)
      Process.sleep(1_100)
      assert snapshot(ctx.db, "old").digest == ctx.before.digest
    end

    test "missing segment or item is an explicit error, never placeholder text", ctx do
      path = ColdHistory.segment_path(ctx.segment)
      File.rename!(path, path <> ".away")
      ColdHistory.drop_cache()

      assert_raise ColdHistory.Unavailable, ~r/segment_missing/, fn ->
        Projection.get(ctx.db, ctx.mid)
      end

      File.rename!(path <> ".away", path)
      ColdHistory.drop_cache()

      other = message!(ctx.db, "old", "user", "written after archive")

      {:ok, _} =
        DB.query(
          ctx.db,
          "INSERT INTO cold_history_members VALUES ('messages', ?1, 'content', ?2)",
          [other, ctx.segment]
        )

      assert_raise ColdHistory.Unavailable, ~r/item_missing/, fn ->
        Projection.get(ctx.db, other)
      end
    end

    test "a changed root setting is not read until a verified rebind", ctx do
      root = ColdHistory.root()
      copy = Path.join(ctx.root, "restored-archive")
      File.cp_r!(root, copy)
      File.rm!(Path.join([copy, "v1", ctx.segment <> ".tbcold"]))
      Application.put_env(:tightbeam, :cold_history_root, copy)
      ColdHistory.drop_cache()

      assert_raise ColdHistory.Unavailable, ~r/archive_root_not_bound_here/, fn ->
        Projection.get(ctx.db, ctx.mid)
      end

      assert {:error, {:segments_unverified, [_]}} = ColdHistory.rebind_root(ctx.db)

      # Portable contract: a complete copy (backup set, or the drive mounted
      # elsewhere) is read after rebind_root verifies it.
      File.cp!(
        ColdHistory.segment_path(ctx.segment) |> String.replace(copy, root),
        Path.join([copy, "v1", ctx.segment <> ".tbcold"])
      )

      assert :ok = ColdHistory.rebind_root(ctx.db)
      File.rename!(root, root <> ".old-location")
      assert snapshot(ctx.db, "old").digest == ctx.before.digest
    end

    test "a slow drive bounds the wait, fails fast, then recovers", ctx do
      ColdHistory.drop_cache()
      Application.put_env(:tightbeam, :cold_history_test_read_delay_ms, 3_000)
      Application.put_env(:tightbeam, :cold_history_read_timeout_ms, 200)
      Application.put_env(:tightbeam, :cold_history_degraded_ms, 1_000)

      {t1, _} =
        :timer.tc(fn ->
          assert_raise ColdHistory.Unavailable, ~r/read_timeout/, fn ->
            Projection.get(ctx.db, ctx.mid)
          end
        end)

      {t2, _} =
        :timer.tc(fn ->
          assert_raise ColdHistory.Unavailable, ~r/archive_root_degraded/, fn ->
            Projection.get(ctx.db, ctx.mid)
          end
        end)

      assert t1 < 1_000_000
      assert t2 < 50_000
      Application.delete_env(:tightbeam, :cold_history_test_read_delay_ms)
      Process.sleep(3_200)
      assert snapshot(ctx.db, "old").digest == ctx.before.digest
    end

    test "principal-gated detail checks visibility before touching the archive", ctx do
      owner = %{kind: "user", id: "flynn", is_admin: false}
      other = %{kind: "user", id: "kay", is_admin: false}

      assert is_binary(
               StateResources.query_message(ctx.db, %{key: {"old", ctx.mid}, principal: owner}).content
             )

      path = ColdHistory.segment_path(ctx.segment)
      File.rename!(path, path <> ".away")
      ColdHistory.drop_cache()

      assert StateResources.query_message(ctx.db, %{key: {"old", ctx.mid}, principal: other}) ==
               nil

      assert StateResources.query_tool_call(ctx.db, %{key: {"old", ctx.tid}, principal: other}) ==
               nil

      assert_raise ColdHistory.Unavailable, ~r/segment_missing/, fn ->
        StateResources.query_message(ctx.db, %{key: {"old", ctx.mid}, principal: owner})
      end
    end

    test "archived sessions cannot be reactivated or receive turns or runtime changes", ctx do
      assert {:error, e1} =
               DB.query(ctx.db, "UPDATE sessions SET state='active' WHERE sessionKey='old'")

      assert Exception.message(e1) =~ "restore archived payloads before reactivation"

      assert {:error, e2} =
               DB.query(
                 ctx.db,
                 "INSERT INTO turns (sessionKey, messageId, origin, prompt, createdAt) VALUES ('old','x','user:flynn','p',1)"
               )

      assert Exception.message(e2) =~ "restore archived payloads before new turns"

      assert {:error, e3} =
               DB.query(
                 ctx.db,
                 "INSERT INTO runtime_changes (id, sessionKey, request, state, createdAt) VALUES ('rc1','old','{}','pending',1)"
               )

      assert Exception.message(e3) =~ "restore archived payloads before runtime changes"

      assert_raise ColdHistory.Unavailable, ~r/restore_required/, fn ->
        ColdHistory.require_live_payloads!(ctx.db, "old")
      end

      assert :ok = ColdHistory.require_live_payloads!(ctx.db, "live")
    end

    test "a killed reader process is replaced and reads continue", ctx do
      assert is_binary(Projection.get(ctx.db, ctx.mid).content)
      pid = Process.whereis(Tightbeam.ColdHistory.Reader)
      assert is_pid(pid)
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
      assert snapshot(ctx.db, "old").digest == ctx.before.digest
      assert Process.whereis(Tightbeam.ColdHistory.Reader) not in [nil, pid]
    end

    test "the database restarts and reads through the reader stage", ctx do
      stop_supervised!(:primary)
      start_supervised!(Supervisor.child_spec({DB, ctx.db_opts}, id: :primary))
      :ok = Tightbeam.TestCase.ensure_all_schemas(ctx.db)
      ColdHistory.drop_cache()
      assert snapshot(ctx.db, "old").digest == ctx.before.digest

      case System.get_env("COLD_READER_EXPORT") do
        nil ->
          :ok

        dir ->
          File.mkdir_p!(dir)
          out = Path.join(dir, "reader-stage.db")
          File.rm(out)
          {:ok, _} = DB.query(ctx.db, "VACUUM INTO ?1", [out])
      end
    end
  end

  describe "REST reads" do
    test "archived detail and collections answer in the REST envelope when the drive is absent",
         ctx do
      _ =
        Tightbeam.Devices.pair(ctx.db, %{
          device_id: "cold-rest",
          claimed_name: "Rest Owner",
          platform: nil,
          model: nil
        })

      device = Tightbeam.Devices.approve(ctx.db, "cold-rest", "flynn")

      key = "rest-old"
      session!(ctx.db, key, device.user_id)
      seed!(ctx.db, key, 6, 9)
      retire!(ctx.db, key)

      {:ok, [[mid]]} =
        DB.query(ctx.db, "SELECT id FROM messages WHERE sessionKey=?1 ORDER BY seq LIMIT 1", [key])

      {:ok, [[tid]]} =
        DB.query(ctx.db, "SELECT id FROM tool_calls WHERE sessionKey=?1 LIMIT 1", [key])

      paths = [
        {"/api/sessions/#{key}/messages/#{mid}", "transcript messages"},
        {"/api/sessions/#{key}/messages", "transcript messages"},
        {"/api/sessions/#{key}/tool-calls/#{tid}", "tool calls"},
        {"/api/sessions/#{key}/tool-calls", "tool calls"},
        {"/api/sessions/#{key}/turn-events", "turn events"}
      ]

      before = Map.new(paths, fn {path, _} -> {path, rest_get(ctx, device.token, path)} end)
      for {path, _} <- paths, do: assert(before[path].status == 200, path)

      _segment = ColdHistoryFixture.archive!(ctx.db, key)

      for {path, _} <- paths do
        r = rest_get(ctx, device.token, path)
        assert {r.status, r.resp_body} == {200, before[path].resp_body}, path
      end

      File.rename!(ColdHistory.root(), ColdHistory.root() <> ".unplugged")
      ColdHistory.drop_cache()

      for {path, resource} <- paths do
        r = rest_get(ctx, device.token, path)
        assert r.status == 503, path
        assert get_resp_header(r, "cache-control") == ["no-store"]

        assert %{
                 "schemaVersion" => 1,
                 "resource" => ^resource,
                 "error" => %{"code" => "history_archive_unavailable", "message" => message}
               } = JSON.decode!(r.resp_body)

        assert message =~ "archive_root_unavailable"
      end

      File.rename!(ColdHistory.root() <> ".unplugged", ColdHistory.root())
      Process.sleep(1_100)

      for {path, _} <- paths do
        r = rest_get(ctx, device.token, path)
        assert {r.status, r.resp_body} == {200, before[path].resp_body}, path
      end
    end
  end

  defp rest_get(ctx, token, path) do
    opts = [
      db: ctx.db,
      base_dir: System.tmp_dir!(),
      handlers: %{},
      cli_token: "tbc_cold_rest",
      firehose_hub: Hub,
      session_status: fn _ -> nil end
    ]

    conn(:get, path)
    |> put_req_header("authorization", "Bearer #{token}")
    |> Router.call(Router.init(opts))
  end

  ## Read paths

  defp transcript(db, key, user \\ "flynn"),
    do: Transcript.read(db, %{params: %{session_key: key, limit: 1000}, principal: {:user, user}})

  defp dispatch(ctx, body) do
    opts = [
      db: ctx.db,
      base_dir: System.tmp_dir!(),
      handlers: %{"transcript" => fn call -> Transcript.read(ctx.db, call) end},
      cli_token: "tbc_cold_reader",
      session_status: fn _ -> nil end
    ]

    conn(:post, "/agent/dispatch", JSON.encode!(body))
    |> put_req_header("authorization", "Bearer tbc_cold_reader")
    |> put_req_header("x-tightbeam-cli-version", Tightbeam.CliCompatibility.required_version())
    |> Router.call(Router.init(opts))
  end

  defp snapshot(db, key) do
    walk = walk_transcript(db, key, "flynn", nil, [])
    admin = walk_transcript(db, key, "root", nil, [])
    feed = Projection.list_after(db, key, nil, 1_000_000)
    gets = Enum.map(feed, &Projection.get(db, &1.id))
    details = Enum.map(feed, &StateResources.query_message(db, &1.id))

    turns =
      keyset(&StateResources.query_turns_for_session_page(db, key, &1, 100), fn r -> [r.seq] end)

    tools =
      keyset(&ToolCalls.page_for_session(db, key, &1, 100, nil, nil), fn r -> [r.seq, r.id] end)

    tool_gets = Enum.map(tools, &ToolCalls.query_by_id(db, &1.id))

    events =
      keyset(&TurnEvents.page_for_session(db, key, &1, 100, nil), fn r ->
        [r.turn_seq, r.turn_event_seq, r.id]
      end)

    event_gets = Enum.map(events, &TurnEvents.query_by_id(db, &1.id))
    wire = Enum.map(feed, &Tightbeam.Wire.Payloads.server_message/1)
    term = [walk, admin, feed, gets, details, turns, tools, tool_gets, events, event_gets]

    %{
      digest: hex(:crypto.hash(:sha256, :erlang.term_to_binary(term, [:deterministic]))),
      json_digest: hex(:crypto.hash(:sha256, JSON.encode!(wire)))
    }
  end

  defp walk_transcript(db, key, user, before, acc) do
    params =
      %{session_key: key, limit: 25}
      |> then(&if(before, do: Map.put(&1, :before, before), else: &1))

    page = Transcript.read(db, %{params: params, principal: {:user, user}})
    acc = page.messages ++ acc
    if page.has_more_before, do: walk_transcript(db, key, user, page.oldest_id, acc), else: acc
  end

  defp keyset(fetch, cursor) do
    Stream.unfold(:earliest, fn
      nil ->
        nil

      boundary ->
        page = fetch.(boundary)

        next =
          if page.flags.has_more_after and page.rows != [],
            do: {:after, cursor.(List.last(page.rows))},
            else: nil

        {page.rows, next}
    end)
    |> Enum.concat()
  end

  ## Synthetic fixture

  defp session!(db, key, owner) do
    Org.create(db, %{
      session_key: key,
      display_name: "Synthetic #{key}",
      owner_user_id: owner,
      origin: "user:#{owner}",
      archetype: "default",
      host: "testhost",
      harness: "claude",
      provider: "anthropic",
      model: Model.new("fable")
    })
  end

  defp retire!(db, key),
    do: {:ok, _} = DB.query(db, "UPDATE sessions SET state='retired' WHERE sessionKey=?1", [key])

  defp seed!(db, key, turns, salt) do
    :rand.seed(:exsss, {salt, turns, 17})

    for i <- 1..turns do
      user_id = message!(db, key, "user", prose(800))

      {:ok, _} =
        DB.query(
          db,
          "INSERT INTO turns (sessionKey, messageId, origin, prompt, model, harness, createdAt, status) VALUES (?1, ?2, 'user:flynn', ?3, 'fable', 'claude', ?4, 'running')",
          [key, user_id, "[from user:flynn]\n\n" <> prose(800), i]
        )

      {:ok, [[turn_seq]]} = DB.query(db, "SELECT seq FROM turns WHERE messageId=?1", [user_id])
      reply = prose(1_200)
      reply_id = message!(db, key, "assistant", reply, reply_to: user_id)

      {:ok, _} =
        TurnEvents.append_assistant_segment(db, key, turn_seq, reply_id, %{
          "type" => "text",
          "text" => reply
        })

      output = %{"stdout" => prose(1_500)}

      {:ok, _} =
        ToolCalls.observe(
          db,
          key,
          turn_seq,
          "htc-#{key}-#{i}",
          ToolCalls.normalize_notification(%{
            "status" => "completed",
            "title" => "Run #{i}",
            "kind" => "execute",
            "rawInput" => %{"command" => "ls #{i}"},
            "rawOutput" => output,
            "content" => [
              %{
                "type" => "content",
                "content" => %{"type" => "text", "text" => String.slice(output["stdout"], 0, 300)}
              }
            ],
            "_meta" => %{"claudeCode" => %{"toolName" => "Bash"}}
          }),
          %{},
          nil
        )

      {:ok, _} =
        DB.query(db, "UPDATE turns SET status='delivered', endedAt=?2 WHERE seq=?1", [
          turn_seq,
          i + 1
        ])
    end
  end

  defp message!(db, key, role, content, opts \\ []) do
    id = "s_" <> Tightbeam.Id.uuid4()

    {:ok, _} =
      DB.query(
        db,
        "INSERT INTO messages (id, sessionKey, role, content, timestamp, sender, replyToMessageId, llmVisibleMessageId, attachments) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?1, '[]')",
        [
          id,
          key,
          role,
          content,
          System.unique_integer([:positive, :monotonic]),
          if(role == "user", do: "user:flynn"),
          opts[:reply_to]
        ]
      )

    id
  end

  @words ~w(session archive payload turn message tool output history cursor reply segment digest)
  defp prose(n) do
    Stream.repeatedly(fn ->
      if :rand.uniform(5) == 1,
        do: Integer.to_string(:rand.uniform(1_000_000), 36),
        else: Enum.random(@words)
    end)
    |> Enum.reduce_while({[], 0}, fn w, {acc, len} ->
      if len >= n, do: {:halt, {acc, len}}, else: {:cont, {[w | acc], len + byte_size(w) + 1}}
    end)
    |> elem(0)
    |> Enum.join(" ")
  end

  defp hex(b), do: Base.encode16(b, case: :lower)
end
