defmodule Tightbeam.ArtifactCaptureTest do
  use Tightbeam.TestCase, async: false

  import ExUnit.CaptureLog
  alias Tightbeam.{ArtifactBlobStore, ArtifactCapture, DB}

  @tag :tmp_dir
  test "a remote exit reports a masked staging error without exposing origin data", %{
    tmp_dir: root
  } do
    db = start_supervised!({DB, path: ":memory:", name: :artifact_capture_test})
    register_hosts(db, %{"fixture-host" => %{ssh: "fixture-sh", base_dir: root}})

    store =
      start_supervised!({ArtifactBlobStore, root: root, disk_space: fn _ -> {:error, :eio} end})

    call = %{params: %{origin_path: "fixture-host:/private-origin"}}

    capture = fn status ->
      ArtifactCapture.record(db, call, %{
        base_dir: root,
        artifact_blob_store: store,
        artifact_capture_runner: fn _argv, collector ->
          {Enum.into(["private-content"], collector), status}
        end
      })
    end

    assert capture_log(fn ->
             assert capture.(0) == %{
                      code: "artifact_capture_failed",
                      message: "could not capture artifact: :eio"
                    }
           end) == ""

    log =
      capture_log(fn ->
        assert capture.(2).code == "artifact_directory_origin"

        assert capture.(9) == %{
                 code: "artifact_capture_failed",
                 message: "could not capture artifact: {:remote_artifact_read_failed, 9}"
               }
      end)

    assert log =~ "exited with status 2 after staging failed (eio)"
    assert log =~ "exited with status 9 after staging failed (eio)"
    refute log =~ "private-origin"
    refute log =~ "private-content"
    refute log =~ "fixture-host"
  end

  test "a failed abort still exits and reports the staging failure it masks" do
    store = aborting_store()
    captured = %{content_sha256: nil, content: "private-capture-content"}

    log =
      capture_log(fn ->
        assert {:normal, {GenServer, :call, [^store, {:abort, _upload}, _timeout]}} =
                 catch_exit(ArtifactCapture.promote(store, captured))
      end)

    assert log =~ "Artifact upload abort failed (normal) after capture failed (eio)"
    refute log =~ "private-capture-content"
  end

  test "a failed abort still exits and reports a capture exception it masks" do
    store = aborting_store()
    captured = %{content_sha256: nil, private: "private-capture-context"}

    log =
      capture_log(fn ->
        assert {:normal, {GenServer, :call, [^store, {:abort, _upload}, _timeout]}} =
                 catch_exit(ArtifactCapture.promote(store, captured))
      end)

    assert log =~ "Artifact upload abort failed (normal) after capture failed (KeyError)"
    refute log =~ "private-capture-context"
  end

  test "an abort exit retains returned database exception classes" do
    db = start_supervised!({DB, path: ":memory:", name: :artifact_capture_empty_schema})

    call = %{
      session_key: "private-artifact-session",
      params: %{origin_path: "/private-artifact-origin"}
    }

    assert_database_abort = fn class ->
      store = aborting_store()

      log =
        capture_log(fn ->
          assert {:normal, {GenServer, :call, [^store, {:abort, _upload}, _timeout]}} =
                   catch_exit(ArtifactCapture.record(db, call, %{artifact_blob_store: store}))
        end)

      assert log =~ "Artifact upload abort failed (normal) after capture failed (#{class})"
      refute log =~ "private-artifact"
      refute log =~ "SELECT"
    end

    assert_database_abort.("MatchError")

    :ok =
      DB.execute(db, """
      CREATE VIEW sessions AS SELECT
        json_extract('private-artifact-invalid-json', '$') AS host,
        'private-artifact-session' AS sessionKey;
      """)

    assert_database_abort.("Tightbeam.DB.Error")
  end

  test "an abort exit retains an atom timeout returned by the body reader" do
    store = aborting_store()

    conn = %Plug.Conn{adapter: {__MODULE__, :private_body_reader}}

    log =
      capture_log(fn ->
        assert {:normal, {GenServer, :call, [^store, {:abort, _upload}, _timeout]}} =
                 catch_exit(ArtifactCapture.upload(conn, store, %{}))
      end)

    assert log =~ "Artifact upload abort failed (normal) after capture failed (timeout)"
    refute log =~ "private_body_reader"
  end

  def read_req_body(:private_body_reader, _opts), do: {:error, :timeout}

  @tag :tmp_dir
  test "a successful abort still propagates the capture exception", %{tmp_dir: root} do
    store = start_supervised!({ArtifactBlobStore, root: root})

    assert_raise KeyError, fn ->
      ArtifactCapture.promote(store, %{content_sha256: nil})
    end

    assert :sys.get_state(store).uploads == %{}
  end

  defp aborting_store do
    store =
      spawn(fn ->
        receive do
          {:"$gen_call", from, {:begin_upload, _opts}} ->
            GenServer.reply(from, {:ok, make_ref()})
        end

        receive do
          {:"$gen_call", from, {:append, _upload, _bytes}} ->
            GenServer.reply(from, {:error, :eio})

            receive do
              {:"$gen_call", _from, {:abort, _upload}} -> :ok
            end

          {:"$gen_call", _from, {:abort, _upload}} ->
            :ok
        end
      end)

    on_exit(fn -> Process.exit(store, :kill) end)
    store
  end
end
