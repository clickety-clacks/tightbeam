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
