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
end
