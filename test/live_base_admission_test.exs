defmodule Tightbeam.LiveBaseAdmissionTest do
  use Tightbeam.TestCase, async: false
  import ExUnit.CaptureLog

  @tag :marker_publication
  test "publication requires target schema and refreshes the retained owner", ctx do
    admission = Tightbeam.LiveBaseAdmission.prepare!(ctx.base, ctx.options)
    File.mkdir_p!(ctx.base)
    marker_path = Path.join(ctx.base, "build-owner.json")

    assert_raise Tightbeam.LiveBaseAdmission.Refusal, ~r/current target stamp/, fn ->
      Tightbeam.LiveBaseAdmission.publish_marker!(admission, [["unknown"]])
    end

    refute File.exists?(marker_path)
    rows = [[hd(Tightbeam.Schema.guard_compatible_stamps())]]
    {:ok, conn} = Exqlite.Sqlite3.open(Path.join(ctx.base, "state.db"))

    :ok =
      Exqlite.Sqlite3.execute(
        conn,
        "CREATE TABLE schema_stamp(shape TEXT); INSERT INTO schema_stamp VALUES ('#{hd(hd(rows))}');"
      )

    :ok = Exqlite.Sqlite3.close(conn)
    current = Tightbeam.LiveBaseAdmission.publish_marker!(admission, rows)
    assert current.stamp == rows
    assert current.transition == nil
    assert current.decision.source == ctx.identity
    assert JSON.decode!(File.read!(marker_path)) == current.marker
    assert Tightbeam.LiveBaseAdmission.revalidate!(current) == current
    before = inventory(ctx.base)
    assert Tightbeam.LiveBaseAdmission.publish_marker!(current, rows) == current
    assert inventory(ctx.base) == before
    refute Enum.any?(File.ls!(ctx.base), &String.contains?(&1, ".tmp-"))
  end

  @tag :marker_publication
  test "publication refuses an intervening marker without replacing it", ctx do
    admission = Tightbeam.LiveBaseAdmission.prepare!(ctx.base, ctx.options)
    File.mkdir_p!(ctx.base)
    write_owner(ctx.base, String.duplicate("f", 64))
    before = inventory(ctx.base)

    assert_raise Tightbeam.LiveBaseAdmission.Refusal, ~r/marker changed/, fn ->
      Tightbeam.LiveBaseAdmission.publish_marker!(
        admission,
        [[hd(Tightbeam.Schema.guard_compatible_stamps())]]
      )
    end

    assert inventory(ctx.base) == before
  end

  @tag :prewrite_revalidation
  test "prewrite changed payload refuses without creating the base", ctx do
    admission = Tightbeam.LiveBaseAdmission.prepare!(ctx.base, ctx.options)
    File.write!(Path.join(ctx.payload, "priv/rule"), "changed-before-write")

    log =
      capture_log(fn ->
        assert_raise Tightbeam.LiveBaseAdmission.Refusal, ~r/payload_manifest_mismatch/, fn ->
          Tightbeam.LiveBaseAdmission.revalidate!(admission)
        end
      end)

    assert_warning_once(log)
    assert log =~ "payload_manifest_mismatch"
    refute File.exists?(ctx.base)
  end

  test "unreadable manifest retains its errno once for each admitted observation", ctx do
    manifest = Path.join(ctx.payload, "build-manifest.json")
    readable = Tightbeam.LiveBaseAdmission.prepare!(ctx.base, ctx.options)

    File.chmod!(manifest, 0o000)

    try do
      assert File.read(manifest) == {:error, :eacces}

      startup_log =
        capture_log(fn ->
          unreadable = Tightbeam.LiveBaseAdmission.prepare!(ctx.base, ctx.options)
          assert unreadable.manifest_observation == {:unreadable, :eacces}
          assert Tightbeam.LiveBaseAdmission.revalidate!(unreadable) == unreadable
        end)

      changed_log =
        capture_log(fn ->
          assert_raise Tightbeam.LiveBaseAdmission.Refusal, fn ->
            Tightbeam.LiveBaseAdmission.revalidate!(readable)
          end
        end)

      for log <- [startup_log, changed_log] do
        assert_warning_once(log)
        assert log =~ "manifest_file_unreadable: eacces"
        refute log =~ ctx.payload
      end

      refute File.exists?(ctx.base)
    after
      File.chmod!(manifest, 0o600)
    end
  end

  @tag :prewrite_revalidation
  test "prewrite changed marker refuses before any SQLite access", ctx do
    admission = Tightbeam.LiveBaseAdmission.prepare!(ctx.base, ctx.options)
    File.mkdir_p!(ctx.base)
    File.write!(Path.join(ctx.base, "state.db"), "must-not-open")
    write_owner(ctx.base, String.duplicate("f", 64))
    before = inventory(ctx.base)

    assert_raise Tightbeam.LiveBaseAdmission.Refusal, ~r/build_transition_required/, fn ->
      Tightbeam.LiveBaseAdmission.revalidate!(admission)
    end

    assert inventory(ctx.base) == before
  end

  @tag :prewrite_revalidation
  test "prewrite rejects a changed but individually compatible schema stamp", ctx do
    [first, second | _] = Tightbeam.Schema.guard_compatible_stamps()
    File.mkdir_p!(ctx.base)
    path = Path.join(ctx.base, "state.db")
    {:ok, conn} = Exqlite.Sqlite3.open(path)

    :ok =
      Exqlite.Sqlite3.execute(
        conn,
        "CREATE TABLE schema_stamp(shape TEXT); INSERT INTO schema_stamp VALUES ('#{first}');"
      )

    :ok = Exqlite.Sqlite3.close(conn)
    write_owner(ctx.base, ctx.identity)
    admission = Tightbeam.LiveBaseAdmission.prepare!(ctx.base, ctx.options)

    # Deliberate synthetic interposition, not a production migration.
    {:ok, changed} = Exqlite.Sqlite3.open(path)
    :ok = Exqlite.Sqlite3.execute(changed, "UPDATE schema_stamp SET shape='#{second}'")
    :ok = Exqlite.Sqlite3.close(changed)
    before = inventory(ctx.base)

    assert_raise Tightbeam.LiveBaseAdmission.Refusal, ~r/admission inputs changed/, fn ->
      Tightbeam.LiveBaseAdmission.revalidate!(admission)
    end

    assert inventory(ctx.base) == before
  end

  @tag :ordinary_inspection
  test "ordinary WAL schema refusal preserves protected bytes while allowing SHM", ctx do
    seed = Path.join(Path.dirname(ctx.base), "wal-seed.db")
    {:ok, conn} = Exqlite.Sqlite3.open(seed)

    try do
      :ok =
        Exqlite.Sqlite3.execute(
          conn,
          "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0; CREATE TABLE schema_stamp(shape TEXT); INSERT INTO schema_stamp VALUES ('unknown');"
        )

      :ok =
        Exqlite.Sqlite3.execute(
          conn,
          "CREATE TABLE protected_effects(id TEXT PRIMARY KEY, payload TEXT); INSERT INTO protected_effects VALUES ('effect-1', 'committed-only-in-wal'); PRAGMA user_version=42;"
        )

      assert [["effect-1", "committed-only-in-wal"]] =
               Tightbeam.DB.run_query(conn, "SELECT id,payload FROM protected_effects", [])

      File.mkdir_p!(ctx.base)
      # Quiescent synthetic source remains open solely to retain its WAL.
      # No SHM exists initially. The selected contract permits its creation,
      # not changes to the main DB or committed WAL frames.
      File.cp!(seed, Path.join(ctx.base, "state.db"))
      File.cp!(seed <> "-wal", Path.join(ctx.base, "state.db-wal"))

      File.write!(
        Path.join(ctx.base, "build-owner.json"),
        JSON.encode!(%{
          "format" => "tightbeam-build-owner/v1",
          "buildIdentity" => ctx.identity
        })
      )

      before = inventory(ctx.base)

      assert_raise Tightbeam.Schema.ShapeError, ~r/incompatible_schema/, fn ->
        Tightbeam.LiveBaseAdmission.prepare!(ctx.base, ctx.options)
      end

      assert_inspection_preserved(ctx.base, before)
    after
      :ok = Exqlite.Sqlite3.close(conn)
    end
  end

  @tag :ordinary_inspection
  test "ordinary inspection reads WAL-only stamp with absent or existing SHM", ctx do
    stamp = hd(Tightbeam.Schema.guard_compatible_stamps())
    seed = Path.join(Path.dirname(ctx.base), "accepted-wal-seed.db")
    {:ok, conn} = Exqlite.Sqlite3.open(seed)

    try do
      :ok =
        Exqlite.Sqlite3.execute(
          conn,
          "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0; CREATE TABLE schema_stamp(shape TEXT); INSERT INTO schema_stamp VALUES ('#{stamp}');"
        )

      :ok =
        Exqlite.Sqlite3.execute(
          conn,
          "CREATE TABLE protected_effects(id TEXT PRIMARY KEY, payload TEXT); INSERT INTO protected_effects VALUES ('effect-1', 'committed-only-in-wal'); PRAGMA user_version=42;"
        )

      assert [["effect-1", "committed-only-in-wal"]] =
               Tightbeam.DB.run_query(conn, "SELECT id,payload FROM protected_effects", [])

      for shm <- [:absent, :present] do
        base = ctx.base <> "-#{shm}?literal#name"
        File.mkdir_p!(base)
        File.cp!(seed, Path.join(base, "state.db"))
        File.cp!(seed <> "-wal", Path.join(base, "state.db-wal"))
        if shm == :present, do: File.cp!(seed <> "-shm", Path.join(base, "state.db-shm"))
        write_owner(base, ctx.identity)
        before = inventory(base)
        admission = Tightbeam.LiveBaseAdmission.prepare!(base, ctx.options)
        assert admission.stamp == [[stamp]]
        assert_inspection_preserved(base, before)
      end
    after
      :ok = Exqlite.Sqlite3.close(conn)
    end
  end

  @tag :ordinary_inspection
  test "ordinary inspection after clean checkpoint preserves content", ctx do
    File.mkdir_p!(ctx.base)
    path = Path.join(ctx.base, "state.db")
    stamp = hd(Tightbeam.Schema.guard_compatible_stamps())
    {:ok, conn} = Exqlite.Sqlite3.open(path)

    :ok =
      Exqlite.Sqlite3.execute(
        conn,
        "PRAGMA journal_mode=WAL; CREATE TABLE schema_stamp(shape TEXT); INSERT INTO schema_stamp VALUES ('#{stamp}');"
      )

    :ok = Exqlite.Sqlite3.close(conn)
    refute File.exists?(path <> "-wal")
    write_owner(ctx.base, ctx.identity)
    before = inventory(ctx.base)
    admission = Tightbeam.LiveBaseAdmission.prepare!(ctx.base, ctx.options)
    assert admission.stamp == [[stamp]]
    assert_inspection_preserved(ctx.base, before)
  end

  @tag :ordinary_inspection
  test "ordinary inspection refuses WAL symlink without writing target", ctx do
    File.mkdir_p!(ctx.base)
    path = Path.join(ctx.base, "state.db")
    {:ok, conn} = Exqlite.Sqlite3.open(path)
    :ok = Exqlite.Sqlite3.execute(conn, "CREATE TABLE schema_stamp(shape TEXT)")
    :ok = Exqlite.Sqlite3.close(conn)
    target = Path.join(Path.dirname(ctx.base), "untouched-target")
    File.write!(target, "do not modify")
    File.ln_s!(target, path <> "-wal")
    write_owner(ctx.base, ctx.identity)
    before = inventory(ctx.base)

    assert_raise RuntimeError, ~r/schema inspection file refused/, fn ->
      Tightbeam.LiveBaseAdmission.prepare!(ctx.base, ctx.options)
    end

    assert File.read!(target) == "do not modify"
    assert File.read_link!(path <> "-wal") == target
    assert inventory(ctx.base) == before
  end

  defp assert_inspection_preserved(base, before) do
    previous = Map.new(before)
    current = Map.new(inventory(base))
    # SHM is coordination state. Existing WAL bytes are NOT exempt: unchanged
    # committed frames and main DB bytes prove no checkpoint/content migration.
    allowed = ["state.db-shm"]

    allowed =
      if not Map.has_key?(previous, "state.db-wal") and Map.has_key?(current, "state.db-wal") do
        assert current["state.db-wal"] == ""
        ["state.db-wal" | allowed]
      else
        allowed
      end

    assert Map.drop(current, allowed) == Map.drop(previous, allowed)

    for name <- allowed, Map.has_key?(current, name) do
      assert File.lstat!(Path.join(base, name)).type == :regular
    end

    protected_hashes = fn values ->
      values
      |> Map.drop(allowed)
      |> Enum.map(fn {name, bytes} ->
        {name, Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)}
      end)
      |> Enum.sort()
    end

    IO.inspect(
      %{
        base: base,
        protected_before: protected_hashes.(previous),
        protected_after: protected_hashes.(current),
        coordination: Map.take(current, allowed) |> Map.keys()
      },
      label: "ordinary-inspection-preservation"
    )
  end

  defp write_owner(base, identity) do
    File.write!(
      Path.join(base, "build-owner.json"),
      JSON.encode!(%{"format" => "tightbeam-build-owner/v1", "buildIdentity" => identity})
    )
  end

  alias Tightbeam.{LiveBaseAdmission, LiveBaseGuard}
  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    payload = Path.join(tmp, "payload")
    base = Path.join(tmp, "base")
    File.mkdir_p!(Path.join(payload, "ebin"))
    File.mkdir_p!(Path.join(payload, "priv"))
    files = [{"ebin/fixture.beam", "synthetic code"}, {"priv/rule", "synthetic rule"}]
    Enum.each(files, fn {path, bytes} -> File.write!(Path.join(payload, path), bytes) end)
    {:ok, manifest} = LiveBaseGuard.generate_manifest(files)
    File.write!(Path.join(payload, "build-manifest.json"), JSON.encode!(manifest))

    %{
      base: base,
      payload: payload,
      options: [payload_root: payload],
      identity: manifest["buildIdentity"]
    }
  end

  test "supported provisioning is fresh without creating a database", ctx do
    template = Path.join(Path.dirname(ctx.base), "template")
    for name <- ~w(adapters homes identity), do: File.mkdir_p!(Path.join(template, name))
    File.write!(Path.join(template, "identity/synthetic"), "public fixture")
    # Adapter packages legitimately contain internal links.
    File.ln_s!("../identity/synthetic", Path.join(template, "adapters/link"))
    candidate_cli = Path.join(Path.dirname(ctx.base), "candidate-cli")
    File.write!(candidate_cli, "candidate CLI")
    Tightbeam.ClientE2E.LegGateway.provision!(template, ctx.base, candidate_cli)
    File.write!(Path.join(ctx.base, "gateway.log"), "pre-admission boot log\n")
    admission = LiveBaseAdmission.prepare!(ctx.base, ctx.options)
    assert admission.stamp == :fresh
    assert admission.marker == :absent
    assert LiveBaseAdmission.revalidate!(admission) == admission
    refute File.exists?(Path.join(ctx.base, "state.db"))
    refute File.exists?(Path.join(ctx.base, "build-owner.json"))
    assert File.read!(Path.join(ctx.base, "identity/synthetic")) == "public fixture"

    File.write!(Path.join(ctx.base, "operator-note"), "preserve")
    assert LiveBaseAdmission.revalidate!(admission) == admission
    assert File.read!(Path.join(ctx.base, "operator-note")) == "preserve"
    refute File.exists?(Path.join(ctx.base, "state.db"))
  end

  test "preboot neighbors remain fresh until a database appears", ctx do
    for name <- ~w(auth bin cli-bin discovered-bin home work diagnostics),
        do: File.mkdir_p!(Path.join(ctx.base, name))

    for name <- ~w(harnesses.json gateway.json gateway.err.log operator-note),
        do: File.write!(Path.join(ctx.base, name), "synthetic neighbor")

    admission = LiveBaseAdmission.prepare!(ctx.base, ctx.options)
    assert admission.stamp == :fresh
    assert admission.marker == :absent
    assert LiveBaseAdmission.revalidate!(admission) == admission
    refute File.exists?(Path.join(ctx.base, "state.db"))
    refute File.exists?(Path.join(ctx.base, "build-owner.json"))

    path = Path.join(ctx.base, "state.db")
    {:ok, conn} = Exqlite.Sqlite3.open(path)
    stamp = hd(Tightbeam.Schema.guard_compatible_stamps())

    :ok =
      Exqlite.Sqlite3.execute(
        conn,
        "CREATE TABLE schema_stamp(shape TEXT); INSERT INTO schema_stamp VALUES ('#{stamp}');"
      )

    :ok = Exqlite.Sqlite3.close(conn)
    bytes = File.read!(path)

    assert_raise LiveBaseAdmission.Refusal, ~r/build_transition_required/, fn ->
      LiveBaseAdmission.revalidate!(admission)
    end

    assert File.read!(path) == bytes
    refute File.exists?(Path.join(ctx.base, "build-owner.json"))
    assert File.read!(Path.join(ctx.base, "operator-note")) == "synthetic neighbor"
  end

  test "freshness observes only DB and marker, leaving neighbor validation to their owners",
       ctx do
    cases = [
      {"state.db-wal", :file},
      {"state.db-shm", :file},
      {"state.db-journal", :file},
      {"adapters", :file},
      {"homes", :file},
      {"identity", :file},
      {"adapters", :symlink},
      {"homes", :symlink},
      {"identity", :symlink},
      {"auth", :symlink},
      {"state.db", :symlink},
      {"build-owner.json", :symlink},
      {"gateway.log", :directory},
      {"gateway.log", :symlink}
    ]

    for {{name, type}, index} <- Enum.with_index(cases) do
      base = ctx.base <> "-observation-#{index}"
      File.mkdir_p!(base)
      path = Path.join(base, name)

      case type do
        :file -> File.write!(path, "preserve")
        :directory -> File.mkdir!(path)
        :symlink -> File.ln_s!("missing-target", path)
      end

      case name do
        "state.db" ->
          assert_raise LiveBaseAdmission.Refusal, ~r/build_transition_required/, fn ->
            LiveBaseAdmission.prepare!(base, ctx.options)
          end

        "build-owner.json" ->
          assert_raise LiveBaseAdmission.Refusal, ~r/invalid marker file/, fn ->
            LiveBaseAdmission.prepare!(base, ctx.options)
          end

        _ ->
          admission = LiveBaseAdmission.prepare!(base, ctx.options)
          assert admission.stamp == :fresh
          assert admission.marker == :absent
          assert LiveBaseAdmission.revalidate!(admission) == admission
      end

      assert File.ls!(base) == [name]

      case type do
        :file -> assert File.read!(path) == "preserve"
        :directory -> assert File.ls!(path) == []
        :symlink -> assert File.read_link!(path) == "missing-target"
      end
    end
  end

  test "matching marker without a database cannot become a fresh provision", ctx do
    File.mkdir_p!(Path.join(ctx.base, "homes"))
    write_owner(ctx.base, ctx.identity)
    marker = File.read!(Path.join(ctx.base, "build-owner.json"))

    assert_raise LiveBaseAdmission.Refusal, ~r/invalid persistent database/, fn ->
      LiveBaseAdmission.prepare!(ctx.base, ctx.options)
    end

    assert File.read!(Path.join(ctx.base, "build-owner.json")) == marker
    refute File.exists?(Path.join(ctx.base, "state.db"))
  end

  test "wrong marker refuses before SQLite can open", ctx do
    File.mkdir_p!(ctx.base)
    File.write!(Path.join(ctx.base, "state.db"), "not SQLite: must never be opened")

    File.write!(
      Path.join(ctx.base, "build-owner.json"),
      JSON.encode!(%{
        "format" => "tightbeam-build-owner/v1",
        "buildIdentity" => String.duplicate("f", 64)
      })
    )

    before = inventory(ctx.base)

    assert_raise LiveBaseAdmission.Refusal, ~r/build_transition_required/, fn ->
      LiveBaseAdmission.prepare!(ctx.base, ctx.options)
    end

    assert inventory(ctx.base) == before
    # Repeat must reach the same marker refusal, leaving the base untouched.
    assert_raise LiveBaseAdmission.Refusal, ~r/build_transition_required/, fn ->
      LiveBaseAdmission.prepare!(ctx.base, ctx.options)
    end

    assert inventory(ctx.base) == before
  end

  test "base aliases canonicalize to one base without creating it", ctx do
    alias_parent = Path.join(Path.dirname(ctx.base), "alias")
    File.ln_s!(Path.dirname(ctx.base), alias_parent)
    admission = LiveBaseAdmission.prepare!(ctx.base, ctx.options)
    assert admission.stamp == :fresh
    refute File.exists?(ctx.base)

    aliased = LiveBaseAdmission.prepare!(Path.join(alias_parent, "base"), ctx.options)
    assert aliased.base == admission.base
    refute File.exists?(ctx.base)
  end

  test "changed and extra payload bytes warn and remain fresh before base creation", ctx do
    cases = [
      {"changed file", fn -> File.write!(Path.join(ctx.payload, "priv/rule"), "changed") end},
      {"extra file",
       fn ->
         File.write!(Path.join(ctx.payload, "priv/rule"), "synthetic rule")
         File.write!(Path.join(ctx.payload, "priv/extra"), "extra")
       end}
    ]

    for {_name, alter_payload} <- cases do
      alter_payload.()

      log =
        capture_log(fn ->
          admission = LiveBaseAdmission.prepare!(ctx.base, ctx.options)
          actual_files = LiveBaseAdmission.payload_files!(ctx.payload)
          {:ok, actual_manifest} = LiveBaseGuard.generate_manifest(actual_files)

          assert admission.stamp == :fresh
          assert admission.manifest_status == :unverified
          assert admission.identity == actual_manifest["buildIdentity"]
          assert admission.marker == :absent
        end)

      assert_warning_once(log)
      assert log =~ "payload_manifest_mismatch"
      refute File.exists?(ctx.base)
    end
  end

  test "invalid manifest JSON reports the safe decoder cause and preserves fresh admission",
       ctx do
    manifest_path = Path.join(ctx.payload, "build-manifest.json")
    private_content = "synthetic-private-manifest-content"
    File.write!(manifest_path, ~s({"private":"#{private_content}"))

    log =
      capture_log(fn ->
        admission = LiveBaseAdmission.prepare!(ctx.base, ctx.options)
        assert admission.stamp == :fresh
        assert admission.manifest_status == :unverified
        assert admission.manifest_problem == :mismatch
        assert admission.identity == ctx.identity
      end)

    assert_warning_once(log)
    assert log =~ "manifest_json_unexpected_end"
    refute log =~ private_content
    refute log =~ manifest_path
    refute File.exists?(ctx.base)
  end

  test "unknown schema refuses read-only without changing database inventory", ctx do
    File.mkdir_p!(ctx.base)
    path = Path.join(ctx.base, "state.db")
    {:ok, conn} = Exqlite.Sqlite3.open(path)

    :ok =
      Exqlite.Sqlite3.execute(
        conn,
        "CREATE TABLE schema_stamp(shape TEXT); INSERT INTO schema_stamp VALUES ('unknown');"
      )

    :ok = Exqlite.Sqlite3.close(conn)

    File.write!(
      Path.join(ctx.base, "build-owner.json"),
      JSON.encode!(%{
        "format" => "tightbeam-build-owner/v1",
        "buildIdentity" => ctx.identity
      })
    )

    before = inventory(ctx.base)

    assert_raise Tightbeam.Schema.ShapeError, ~r/incompatible_schema/, fn ->
      LiveBaseAdmission.prepare!(ctx.base, ctx.options)
    end

    assert inventory(ctx.base) == before
  end

  defp inventory(base) do
    base
    |> File.ls!()
    |> Enum.sort()
    |> Enum.map(fn name ->
      {name, File.read!(Path.join(base, name))}
    end)
  end

  defp assert_warning_once(log) do
    warning = "build identity could not be verified from build-manifest.json"
    assert log =~ warning
    assert length(Regex.scan(Regex.compile!(Regex.escape(warning)), log)) == 1
  end
end
