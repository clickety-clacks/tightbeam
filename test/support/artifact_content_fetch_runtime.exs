[payload, base] = System.argv()
true = Path.expand(payload) == Path.expand(Application.app_dir(:tightbeam))
false = File.exists?(base)
{:ok, _} = Application.ensure_all_started(:exqlite)
{:ok, _} = Application.ensure_all_started(:crypto)
import ExUnit.Assertions
alias Tightbeam.{ArtifactContent, Artifacts, DB, Org, Placement, Schema, WorkspaceCleanup}

opts = [path: Path.join(base, "state.db"), name: nil, guard_inputs: []]
{:ok, db} = DB.start_link(opts)
:ok = Schema.ensure_all(db)
:ok = DB.assert_base_admitted!(db, base)
{:ok, _} = Task.Supervisor.start_link(name: Tightbeam.TurnTaskSupervisor)

config = %{
  db: db,
  base_dir: base,
  workspace_archive_reserve_bytes: 0,
  workspace_archive_reserve_percent: 0,
  workspace_cleanup_runner: &WorkspaceCleanup.system_runner/3
}

:ok =
  DB.execute(db, """
  INSERT INTO sessions(sessionKey,displayName,ownerUserId,origin,archetype,harness,provider,model,createdAt,updatedAt)
  VALUES('content-fixture','content','fixture','user:fixture','coder','fixture','fixture_provider','fixture-model',1,1);
  INSERT INTO work_items(id,title,ownerUserId,createdByUser,createdAt)
  VALUES('wi_content_fixture','Content fixture','fixture','fixture',1);
  """)

key = "content-fixture"

{:ok, _} =
  DB.query(db, "UPDATE sessions SET host=?2 WHERE sessionKey=?1", [
    key,
    Placement.local_host_name()
  ])

workspace = Placement.workdir_path(config, Org.get(db, key))
File.mkdir_p!(workspace)

expected =
  try do
    recorded =
      for {filename, bytes} <- [{"binary.dat", <<0, 255, 128, 13, 10>>}, {"empty.dat", <<>>}] do
        File.write!(Path.join(workspace, filename), bytes)

        artifact =
          Artifacts.record(db, %{
            principal: {:session, "content-fixture"},
            session_key: "content-fixture",
            params: %{
              kind: "data",
              title: "Stored bytes",
              origin_path: Path.join(workspace, filename),
              content_base64: Base.encode64(bytes),
              work_item_id: "wi_content_fixture"
            }
          })

        assert %{content: ^bytes} = ArtifactContent.fetch(db, artifact.artifact_id)
        {artifact, bytes}
      end

    assert {:ok, _} =
             DB.query(db, "UPDATE sessions SET state='retired' WHERE sessionKey=?1", [key])

    assert %{status: "completed"} = WorkspaceCleanup.process_session(config, db, key)

    refute File.exists?(workspace)

    for {artifact, bytes} <- recorded do
      archived = Artifacts.get(db, artifact.artifact_id)
      assert archived.state == "archived"
      assert File.read!(archived.home) == bytes

      fetched = %{
        artifact_id: artifact.artifact_id,
        content_sha256: Base.encode16(:crypto.hash(:sha256, bytes), case: :lower),
        content_size: byte_size(bytes),
        content: bytes
      }

      assert ArtifactContent.fetch(db, artifact.artifact_id) == fetched
      File.rm!(archived.home)
      assert Artifacts.release(db, artifact.artifact_id).state == "released"
      assert ArtifactContent.fetch(db, artifact.artifact_id) == fetched
      fetched
    end
  after
    GenServer.stop(db)
  end

{:ok, reopened} = DB.start_link(opts)

try do
  :ok = Schema.ensure_all(reopened)
  :ok = DB.assert_base_admitted!(reopened, base)

  for fetched <- expected do
    assert ArtifactContent.fetch(reopened, fetched.artifact_id) == fetched
    assert Artifacts.get(reopened, fetched.artifact_id).state == "released"
  end

  IO.puts("artifact-content-fetch-restart: ok")
after
  GenServer.stop(reopened)
end
