defmodule Tightbeam.ArtifactBlobStoreTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.ArtifactBlobStore, as: Store

  setup test do
    root = Path.join(System.tmp_dir!(), "artifact-blobs-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(root) end)

    store =
      start_supervised!(
        {Store,
         root: root,
         budget_bytes: test[:budget_bytes] || 4,
         floor_bytes: 100,
         floor_percent: 10,
         disk_space: fn _ -> {:ok, 2_000, 1_000} end}
      )

    %{store: store, root: root}
  end

  test "unset and nil budgets use disk capacity without a default cap", ctx do
    for budget <- [[], [budget_bytes: nil]] do
      store =
        start_supervised!(
          {Store,
           [
             root: Path.join(ctx.root, "unlimited-#{length(budget)}"),
             floor_bytes: 100,
             floor_percent: 0,
             disk_space: fn _ -> {:ok, 200_000_000_000, 100_000_000_000} end
           ] ++ budget},
          id: {:unlimited, budget}
        )

      assert {:ok, %{effective_limit_bytes: 99_999_999_900}} = Store.capacity(store)
      {:ok, upload} = Store.begin_upload(store)
      assert :ok = Store.append(store, upload, "content")
      assert {:ok, %{custody: "pinned"}} = Store.finish(store, upload)
    end
  end

  test "nil budget still refuses uploads that cross the disk free floor", ctx do
    store =
      start_supervised!(
        {Store,
         root: Path.join(ctx.root, "floor"),
         budget_bytes: nil,
         floor_bytes: 100,
         floor_percent: 0,
         disk_space: fn _ -> {:ok, 2_000, 102} end},
        id: :unlimited_floor
      )

    {:ok, upload} = Store.begin_upload(store)
    assert :ok = Store.append(store, upload, "content")

    assert {:error, {:capacity, %{effective_limit_bytes: 2, free_floor_bytes: 100}}} =
             Store.finish(store, upload)
  end

  test "full store wakes Main once, repeats after 24 hours, and rearms after recovery", ctx do
    db = start_supervised!({Tightbeam.DB, path: ":memory:", name: :blob_notice_test})
    :ok = ensure_all_schemas(db)
    main = ensure_main_session(db, "owner-a")
    {:ok, controls} = Agent.start_link(fn -> %{at: 1_000, free: 200} end)
    on_exit(fn -> if Process.alive?(controls), do: Agent.stop(controls) end)

    store =
      start_supervised!(
        {Store,
         name: nil,
         root: Path.join(ctx.root, "notices"),
         db: db,
         budget_bytes: 64,
         floor_bytes: 100,
         floor_percent: 10,
         clock: fn -> Agent.get(controls, & &1.at) end,
         disk_space: fn _ -> {:ok, 2_000, Agent.get(controls, & &1.free)} end},
        id: :notice_store
      )

    refuse = fn ->
      call = %{params: %{title: "Capacity specimen", content_base64: Base.encode64("larger")}}

      assert %{code: "artifact_store_full"} =
               Tightbeam.ArtifactCapture.record(db, call, %{artifact_blob_store: store})
    end

    notices = fn ->
      {:ok, rows} =
        Tightbeam.DB.query(db, "SELECT sessionKey,prompt,class FROM wakes ORDER BY createdAt")

      rows
    end

    refuse.()
    assert [[key, prompt, "blocker"]] = notices.()
    assert key == main.session_key
    assert prompt =~ "Capacity specimen (6 bytes)"
    assert prompt =~ "used 0 bytes versus effective limit 0 bytes"
    assert prompt =~ "volume free 200 bytes versus floor 200 bytes"
    assert prompt =~ "second drive"
    assert prompt =~ "with the user's yes"
    assert prompt =~ "TIGHTBEAM_ARTIFACT_BLOB_BUDGET_BYTES"
    assert prompt =~ "TIGHTBEAM_ARTIFACT_BLOB_FREE_FLOOR_BYTES"
    assert prompt =~ "TIGHTBEAM_ARTIFACT_BLOB_FREE_FLOOR_PERCENT"

    refuse.()
    assert length(notices.()) == 1
    Agent.update(controls, &%{&1 | at: &1.at + 24 * 60 * 60 * 1000 - 1})
    refuse.()
    assert length(notices.()) == 1
    Agent.update(controls, &%{&1 | at: &1.at + 1})
    refuse.()
    assert length(notices.()) == 2

    Agent.update(controls, &%{&1 | free: 1_000})
    assert {:ok, %{effective_limit_bytes: 64}} = Store.capacity(store)
    Agent.update(controls, &%{&1 | free: 200})
    refuse.()
    assert length(notices.()) == 3
  end

  test "a full episode survives a store restart and recovery clears it durably", ctx do
    %{db: db, store: store, opts: opts} = notice_fixture(ctx)
    refuse_record(db, store)
    assert notice_count(db) == 1

    assert :ok = stop_supervised(:durable_notice_store)
    store = start_supervised!({Store, opts}, id: :durable_notice_store)
    refuse_record(db, store)
    assert notice_count(db) == 1

    # Recover enough room for the refused upload, then restart before the next crossing.
    assert :ok = stop_supervised(:durable_notice_store)

    store =
      start_supervised!({Store, Keyword.put(opts, :budget_bytes, 64)}, id: :durable_notice_store)

    assert {:ok, %{effective_limit_bytes: 64}} = Store.capacity(store)
    assert :ok = stop_supervised(:durable_notice_store)
    store = start_supervised!({Store, opts}, id: :durable_notice_store)
    refuse_record(db, store)
    assert notice_count(db) == 2
  end

  for table <- ["wakes", "org_settings"] do
    test "capture refusal and other uploads survive a failed #{table} insert", ctx do
      %{db: db, store: store} = notice_fixture(ctx)
      {:ok, pending} = Store.begin_upload(store)
      assert :ok = Store.append(store, pending, "fo")

      :ok =
        Tightbeam.DB.execute(db, """
        CREATE TRIGGER fail_notice BEFORE INSERT ON #{unquote(table)}
        BEGIN SELECT RAISE(ABORT, 'notice persistence fixture failure'); END;
        """)

      log = ExUnit.CaptureLog.capture_log(fn -> refuse_record(db, store) end)
      assert log =~ "Artifact store full notice persistence failed"
      assert log =~ "Tightbeam.DB.Error"
      refute log =~ "notice persistence fixture failure"
      assert Process.alive?(store)
      assert notice_count(db) == 0
      assert :ok = Store.append(store, pending, "ur")
      assert {:ok, %{custody: "pinned", size: 4}} = Store.finish(store, pending)

      :ok = Tightbeam.DB.execute(db, "DROP TRIGGER fail_notice")
      refuse_record(db, store)
      assert notice_count(db) == 1
    end
  end

  test "capture refusal survives a database call exit", ctx do
    %{db: db, store: store} = notice_fixture(ctx)
    assert :ok = stop_supervised(:durable_notice_db)

    log = ExUnit.CaptureLog.capture_log(fn -> refuse_record(db, store) end)
    assert log =~ "Artifact store full notice persistence exit noproc: process unavailable"
    assert Process.alive?(store)
    assert {:ok, %{used_bytes: 0}} = Store.capacity(store)
  end

  test "notice loading logs a safe SQLite prepare category", ctx do
    %{opts: opts} = notice_fixture(ctx)
    assert :ok = stop_supervised(:durable_notice_store)

    fresh_db =
      start_supervised!({Tightbeam.DB, path: ":memory:", name: nil}, id: :fresh_notice_db)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        store =
          start_supervised!({Store, Keyword.put(opts, :db, fresh_db)}, id: :durable_notice_store)

        assert {:ok, %{used_bytes: 0}} = Store.capacity(store)
      end)

    assert log =~ "Artifact store full notice persistence failed (MatchError: no such table)"
    refute log =~ "org_settings"
  end

  test "capture refusal survives an in-flight database owner shutdown", ctx do
    %{db: db, store: store} = notice_fixture(ctx)
    assert :ok = :sys.suspend(db)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        caller = Task.async(fn -> refuse_record(db, store) end)
        await_notice_call(db, store, 100)
        assert :ok = :sys.terminate(db, {:shutdown, "private-db-owner-detail"})
        assert %{code: "artifact_store_full"} = Task.await(caller)
      end)

    assert log =~ "Artifact store full notice persistence exit shutdown: process shut down"
    refute log =~ "private-db-owner-detail"
    assert Process.alive?(store)
    assert {:ok, %{used_bytes: 0}} = Store.capacity(store)
  end

  defp await_notice_call(_db, _store, 0),
    do: flunk("notice transaction did not reach the DB owner")

  defp await_notice_call(db, store, attempts) do
    {:messages, messages} = Process.info(db, :messages)

    unless Enum.any?(messages, &match?({:"$gen_call", {^store, _}, {:transaction, _}}, &1)) do
      Process.sleep(10)
      await_notice_call(db, store, attempts - 1)
    end
  end

  defp notice_fixture(ctx) do
    db =
      start_supervised!({Tightbeam.DB, path: ":memory:", name: :durable_notice_db},
        id: :durable_notice_db
      )

    :ok = ensure_all_schemas(db)
    ensure_main_session(db, "owner-a")

    opts = [
      name: nil,
      root: Path.join(ctx.root, "durable-notices"),
      db: db,
      budget_bytes: 4,
      floor_bytes: 100,
      floor_percent: 10,
      disk_space: fn _ -> {:ok, 2_000, 1_000} end
    ]

    store = start_supervised!({Store, opts}, id: :durable_notice_store)
    %{db: db, store: store, opts: opts}
  end

  defp refuse_record(db, store) do
    call = %{params: %{title: "Capacity specimen", content_base64: Base.encode64("larger")}}

    assert %{code: "artifact_store_full"} =
             Tightbeam.ArtifactCapture.record(db, call, %{artifact_blob_store: store})
  end

  defp notice_count(db) do
    {:ok, [[count]]} = Tightbeam.DB.query(db, "SELECT count(*) FROM wakes")
    count
  end

  test "one digest occupies the store once and can be reused at capacity", ctx do
    {:ok, first} = Store.begin_upload(ctx.store)
    assert :ok = Store.append(ctx.store, first, "fo")

    assert {:ok, %{staged_bytes: 2, used_bytes: 0, free_floor_bytes: 200}} =
             Store.capacity(ctx.store)

    assert :ok = Store.append(ctx.store, first, "ur")
    assert {:ok, %{custody: "pinned", sha256: sha, size: 4}} = Store.finish(ctx.store, first)
    assert {:ok, %{bytes: "four"}} = Store.inspect_blob(ctx.root, sha, 4)

    {:ok, duplicate} = Store.begin_upload(ctx.store)
    assert :ok = Store.append(ctx.store, duplicate, "four")
    assert {:ok, %{custody: "pinned", sha256: ^sha}} = Store.finish(ctx.store, duplicate)

    assert {:ok, %{used_bytes: 4, staged_bytes: 0, effective_limit_bytes: 4}} =
             Store.capacity(ctx.store)
  end

  test "capacity refuses by default and only an opted-in recording can become unpinned", ctx do
    {:ok, refused} = Store.begin_upload(ctx.store)
    assert :ok = Store.append(ctx.store, refused, "larger")

    assert {:error, {:capacity, %{effective_limit_bytes: 4, free_bytes: 1_000}}} =
             Store.finish(ctx.store, refused)

    {:ok, fallback} = Store.begin_upload(ctx.store, allow_unpinned: true)
    assert :ok = Store.append(ctx.store, fallback, "larger")
    assert {:ok, %{custody: "unpinned", sha256: sha}} = Store.finish(ctx.store, fallback)
    assert {:error, :enoent} = Store.inspect_blob(ctx.root, sha, 4)
  end

  @tag budget_bytes: 8
  test "a corrupt blob is quarantined and replaced by the intact upload", ctx do
    {:ok, first} = Store.begin_upload(ctx.store)
    assert :ok = Store.append(ctx.store, first, "four")
    assert {:ok, %{sha256: sha}} = Store.finish(ctx.store, first)
    assert {:ok, %{home: blob_path}} = Store.inspect_blob(ctx.root, sha, 4)
    File.write!(blob_path, "bad!")

    {:ok, repair} = Store.begin_upload(ctx.store)
    assert :ok = Store.append(ctx.store, repair, "four")
    assert {:ok, %{custody: "pinned", sha256: ^sha}} = Store.finish(ctx.store, repair)
    assert {:ok, %{bytes: "four", sha256: ^sha}} = Store.inspect_blob(ctx.root, sha, 4)
    assert [quarantine] = Path.wildcard(Path.join(ctx.root, "quarantine/*"))
    assert File.read!(quarantine) == "bad!"
    assert {:ok, %{used_bytes: 8}} = Store.capacity(ctx.store)
  end

  @tag budget_bytes: 8192
  test "tombstones are atomic audit files, idempotent, and free the replaced bytes", ctx do
    bytes = String.duplicate("payload", 100)
    {:ok, upload} = Store.begin_upload(ctx.store)
    :ok = Store.append(ctx.store, upload, bytes)
    {:ok, %{sha256: sha}} = Store.finish(ctx.store, upload)
    {:ok, %{home: path}} = Store.inspect_blob(ctx.root, sha, 0)
    {:ok, metadata} = Store.tombstone(ctx.store, sha, "session:fixture", "no longer needed")
    assert metadata["sha256"] == sha
    assert metadata["size"] == byte_size(bytes)
    assert metadata["who"] == "session:fixture"
    assert is_integer(metadata["when"])
    assert metadata["why"] == "no longer needed"
    assert {:error, {:tombstoned, ^metadata}} = Store.inspect_blob(ctx.root, sha, 0)
    assert {:error, {:tombstoned, ^metadata}} = Store.inspect_blob(ctx.root, sha, 10_000)
    assert {:ok, ^metadata} = Store.tombstone(ctx.store, sha, "another actor", "later reason")

    assert ["TIGHTBEAM-ARTIFACT-BLOB-TOMBSTONE-V1", json] =
             String.split(File.read!(path), "\n", parts: 2)

    assert JSON.decode!(json) == metadata
    assert Path.wildcard(path <> ".tombstone-*") == []
    size = File.stat!(path).size
    assert size < byte_size(bytes)
    assert {:ok, %{used_bytes: ^size, staged_bytes: 0}} = Store.capacity(ctx.store)
    :ok = stop_supervised(Store)

    restarted =
      start_supervised!(
        {Store,
         root: ctx.root,
         budget_bytes: 8192,
         floor_bytes: 0,
         floor_percent: 0,
         disk_space: fn _ -> {:ok, 20_000, 10_000} end}
      )

    assert {:ok, %{used_bytes: ^size}} = Store.capacity(restarted)
    assert {:error, {:tombstoned, ^metadata}} = Store.inspect_blob(ctx.root, sha, 0)
  end

  @tag budget_bytes: 4096
  test "a capture already in flight restores tombstoned content without quarantine", ctx do
    {:ok, upload} = Store.begin_upload(ctx.store)
    :ok = Store.append(ctx.store, upload, "four")
    {:ok, %{sha256: sha}} = Store.finish(ctx.store, upload)
    {:ok, concurrent} = Store.begin_upload(ctx.store, expected_sha: sha)
    :ok = Store.append(ctx.store, concurrent, "four")
    assert {:ok, _} = Store.tombstone(ctx.store, sha, "fixture", "obsolete")
    assert {:ok, %{sha256: ^sha, custody: "pinned"}} = Store.finish(ctx.store, concurrent)
    assert {:ok, %{bytes: "four", sha256: ^sha}} = Store.inspect_blob(ctx.root, sha, 4)
    assert {:ok, %{used_bytes: 4, staged_bytes: 0}} = Store.capacity(ctx.store)
    assert Path.wildcard(Path.join(ctx.root, "quarantine/*")) == []
  end

  @tag budget_bytes: 4096
  test "magic-prefixed captured bytes remain readable and recapturable", ctx do
    magic = "TIGHTBEAM-ARTIFACT-BLOB-TOMBSTONE-V1\n"

    examples = [
      magic <> "not JSON",
      magic <>
        JSON.encode!(%{
          "who" => "example",
          "when" => 1,
          "why" => "content, not a tombstone",
          "sha256" => String.duplicate("a", 64),
          "size" => 1
        })
    ]

    for bytes <- examples do
      {:ok, upload} = Store.begin_upload(ctx.store)
      :ok = Store.append(ctx.store, upload, bytes)
      {:ok, %{sha256: sha}} = Store.finish(ctx.store, upload)
      assert {:ok, %{sha256: ^sha, bytes: ^bytes}} = Store.inspect_blob(ctx.root, sha, 4096)
      # Deduplication and restoration both preserve ordinary magic-prefixed content.
      for step <- [:deduplicate, :restore] do
        if step == :restore do
          assert {:ok, metadata} =
                   Store.tombstone(ctx.store, sha, "actual actor", "actual reason")

          assert metadata["who"] == "actual actor"
          assert metadata["why"] == "actual reason"
          assert {:error, {:tombstoned, ^metadata}} = Store.inspect_blob(ctx.root, sha, 0)
        end

        {:ok, again} = Store.begin_upload(ctx.store, expected_sha: sha)
        :ok = Store.append(ctx.store, again, bytes)
        assert {:ok, %{sha256: ^sha, custody: "pinned"}} = Store.finish(ctx.store, again)
        assert {:ok, %{sha256: ^sha, bytes: ^bytes}} = Store.inspect_blob(ctx.root, sha, 4096)
      end
    end
  end

  @tag budget_bytes: 4096
  test "a mismatching file must parse exactly and name the expected hash to be a tombstone",
       ctx do
    {:ok, upload} = Store.begin_upload(ctx.store)
    :ok = Store.append(ctx.store, upload, "four")
    {:ok, %{sha256: sha}} = Store.finish(ctx.store, upload)
    {:ok, %{home: path}} = Store.inspect_blob(ctx.root, sha, 4)

    metadata = %{
      "who" => "fixture",
      "when" => 1,
      "why" => "retired",
      "sha256" => sha,
      "size" => 4
    }

    for invalid <- [
          Map.put(metadata, "sha256", String.duplicate("f", 64)),
          Map.put(metadata, "extra", true)
        ] do
      File.write!(path, "TIGHTBEAM-ARTIFACT-BLOB-TOMBSTONE-V1\n" <> JSON.encode!(invalid))
      assert {:ok, %{sha256: observed}} = Store.inspect_blob(ctx.root, sha, 0)
      assert observed != sha
    end
  end

  @tag budget_bytes: 4096
  test "relocated capture preserves read-only targets and tombstoning frees secondary bytes",
       ctx do
    {:ok, upload} = Store.begin_upload(ctx.store)
    :ok = Store.append(ctx.store, upload, "four")
    {:ok, %{sha256: sha}} = Store.finish(ctx.store, upload)
    {:ok, %{home: path}} = Store.inspect_blob(ctx.root, sha, 4)
    secondary = Path.join(ctx.root, "secondary")
    File.mkdir_p!(secondary)
    target = Path.join(secondary, sha)
    File.rename!(path, target)
    File.ln_s!(target, path)
    assert {:error, :archive_home_not_a_regular_file} = Store.inspect_blob(ctx.root, sha, 4)
    roots = [secondary]
    assert {:ok, %{bytes: "four", sha256: ^sha}} = Store.inspect_blob(ctx.root, sha, 4, roots)

    assert {:ok, %{bytes: "four"}} =
             Store.inspect_blob(ctx.root, sha, 4, [Path.join(ctx.root, "unused"), secondary])

    previous = Application.fetch_env(:tightbeam, :artifact_blob_secondary_roots)
    Application.put_env(:tightbeam, :artifact_blob_secondary_roots, roots)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:tightbeam, :artifact_blob_secondary_roots, value)
        :error -> Application.delete_env(:tightbeam, :artifact_blob_secondary_roots)
      end
    end)

    assert Store.options(ctx.root)[:secondary_roots] == roots
    assert {:ok, %{bytes: "four"}} = Store.inspect_blob(ctx.root, sha, 4)
    :ok = stop_supervised(Store)

    store =
      start_supervised!(
        {Store,
         root: ctx.root,
         secondary_roots: roots,
         budget_bytes: 4096,
         floor_bytes: 0,
         floor_percent: 0,
         disk_space: fn _ -> {:ok, 20_000, 10_000} end}
      )

    assert {:ok, %{used_bytes: 4}} = Store.capacity(store)
    File.chmod!(target, 0o400)
    link = File.read_link!(path)
    # Capture can deduplicate without writing through or replacing the link.
    {:ok, duplicate} = Store.begin_upload(store)
    :ok = Store.append(store, duplicate, "four")
    assert {:ok, %{sha256: ^sha}} = Store.finish(store, duplicate)
    assert {:ok, %{type: :symlink}} = File.lstat(path)
    assert File.read_link!(path) == link
    assert File.read!(target) == "four"
    assert {:ok, %{used_bytes: 4, staged_bytes: 0}} = Store.capacity(store)
    File.chmod!(target, 0o600)
    File.write!(target, "bad!")
    # Tombstoning must not remove a secondary target whose hash changed.
    assert {:error, :blob_hash_mismatch} = Store.tombstone(store, sha, "fixture", "retired")
    assert File.read_link!(path) == link
    assert File.read!(target) == "bad!"
    File.write!(target, "four")
    {:ok, marker} = Store.tombstone(store, sha, "fixture", "retired")
    assert {:ok, %{type: :regular, size: size}} = File.lstat(path)
    assert {:error, {:tombstoned, ^marker}} = Store.inspect_blob(ctx.root, sha, 4, roots)
    refute File.exists?(target)
    assert {:ok, ^marker} = Store.tombstone(store, sha, "fixture", "retired")
    assert {:ok, %{used_bytes: ^size}} = Store.capacity(store)
  end

  test "secondary roots reject escapes, prefix siblings, directories, and report dangling links",
       ctx do
    root = Path.join(ctx.root, "secondary")
    sibling = root <> "-other"
    File.mkdir_p!(root)
    File.mkdir_p!(sibling)
    target = Path.join(sibling, "content")
    File.write!(target, "four")
    sha = Base.encode16(:crypto.hash(:sha256, "four"), case: :lower)
    path = Path.join([ctx.root, "blobs", String.slice(sha, 0, 2), sha])
    File.mkdir_p!(Path.dirname(path))
    File.ln_s!(target, path)

    assert {:error, :archive_home_not_a_regular_file} =
             Store.inspect_blob(ctx.root, sha, 4, [root])

    # A symlink within an allowed root that resolves outside is also refused.
    inner = Path.join(root, "escape")
    File.ln_s!(target, inner)
    File.rm!(path)
    File.ln_s!(inner, path)

    assert {:error, :archive_home_not_a_regular_file} =
             Store.inspect_blob(ctx.root, sha, 4, [root])

    File.rm!(path)
    File.ln_s!(root, path)

    assert {:error, :archive_home_not_a_regular_file} =
             Store.inspect_blob(ctx.root, sha, 4, [root])

    File.rm!(path)
    File.ln_s!(Path.join(root, "missing"), path)

    assert {:error, :artifact_blob_symlink_dangling} =
             Store.inspect_blob(ctx.root, sha, 4, [root])

    :ok = stop_supervised(Store)
    restarted = start_supervised!({Store, root: ctx.root, secondary_roots: [root]})
    assert {:ok, %{used_bytes: size}} = Store.capacity(restarted)
    assert size == File.lstat!(path).size
  end

  test "tombstoning refuses unknown and malformed hashes without creating files", ctx do
    assert {:error, :enoent} =
             Store.tombstone(ctx.store, String.duplicate("a", 64), "fixture", "unused")

    assert {:error, :invalid_tombstone_input} =
             Store.tombstone(ctx.store, "../unknown", "fixture", "unused")

    assert {:ok, %{used_bytes: 0}} = Store.capacity(ctx.store)
    assert Path.wildcard(Path.join(ctx.root, "blobs/**/*")) == []
  end

  test "an expected hash mismatch refuses even if the caller allowed an unpinned row", ctx do
    expected = String.duplicate("a", 64)
    {:ok, upload} = Store.begin_upload(ctx.store, expected_sha: expected, allow_unpinned: true)
    assert :ok = Store.append(ctx.store, upload, "larger")
    assert {:error, {:sha_mismatch, ^expected, observed}} = Store.finish(ctx.store, upload)
    assert observed != expected
    assert {:ok, %{used_bytes: 0, staged_bytes: 0}} = Store.capacity(ctx.store)
  end

  test "abort logs the filesystem reason when a staging file cannot be removed", ctx do
    {:ok, upload} = Store.begin_upload(ctx.store)
    assert :ok = Store.append(ctx.store, upload, "four")
    assert [staged] = Path.wildcard(Path.join(ctx.root, "staging/*"))
    File.rm!(staged)

    log = ExUnit.CaptureLog.capture_log(fn -> assert :ok = Store.abort(ctx.store, upload) end)

    assert log =~
             "Could not remove artifact staging file (enoent): #{:file.format_error(:enoent)}"

    refute log =~ staged
  end

  test "the default capacity probe logs the exit status without command output", ctx do
    bin = Path.join(ctx.root, "bin")
    File.mkdir_p!(bin)
    df = Path.join(bin, "df")
    File.write!(df, "#!/bin/sh\nprintf 'df-private-path-marker: %s\\n' \"$2\" >&2\nexit 23\n")
    File.chmod!(df, 0o700)

    path = System.fetch_env!("PATH")
    System.put_env("PATH", bin <> ":" <> path)
    on_exit(fn -> System.put_env("PATH", path) end)

    store = start_supervised!({Store, name: nil, root: ctx.root}, id: :default_capacity_store)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, :artifact_filesystem_capacity_unavailable} = Store.capacity(store)
      end)

    assert log =~ "df_exit"
    assert log =~ "exit status 23"
    refute log =~ "df-private-path-marker"

    File.write!(
      df,
      "#!/bin/sh\nprintf 'df-private-path-marker: 900 1 899 1%% \\n' >&2\n" <>
        "printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\\n'\n" <>
        "printf 'fixture 100 25 75 25%% /\\n'\n"
    )

    assert {:ok, %{free_bytes: 76_800}} = Store.capacity(store)
  end

  test "the default capacity probe preserves the missing df launch error", ctx do
    bin = Path.join(ctx.root, "bin")
    File.mkdir_p!(bin)
    File.ln_s!("/bin/sh", Path.join(bin, "sh"))

    path = System.fetch_env!("PATH")
    System.put_env("PATH", bin)
    on_exit(fn -> System.put_env("PATH", path) end)

    assert System.find_executable("sh")
    refute System.find_executable("df")
    {:ok, store} = GenServer.start(Store, root: ctx.root)

    assert {{:enoent, _stacktrace}, {GenServer, :call, _}} =
             catch_exit(Store.capacity(store))
  end

  test "capacity reports unexpected stat failures while using the same ancestor", ctx do
    parent = ctx.root
    root = Path.join(parent, "private-stat-fixture")
    File.mkdir_p!(parent)
    owner = self()

    store =
      start_supervised!(
        {Store,
         root: root,
         disk_space: fn directory ->
           send(owner, {:capacity_probe, directory})
           {:ok, 2_000, 1_000}
         end},
        id: :stat_capacity_store
      )

    missing_log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, %{free_bytes: 1_000}} = Store.capacity(store)
      end)

    assert_received {:capacity_probe, ^parent}
    refute missing_log =~ "stat artifact storage directory"

    File.ln_s!(Path.basename(root), root)

    failed_log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, %{free_bytes: 1_000}} = Store.capacity(store)
      end)

    assert_received {:capacity_probe, ^parent}
    assert failed_log =~ "Could not stat artifact storage directory (eloop)"
    refute failed_log =~ "private-stat-fixture"

    File.rm!(root)
    target = Path.join(parent, "target")
    File.mkdir_p!(target)
    File.ln_s!(target, root)

    assert {:ok, %{free_bytes: 1_000}} = Store.capacity(store)
    assert_received {:capacity_probe, ^root}
  end
end
