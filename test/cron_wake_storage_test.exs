defmodule Tightbeam.CronWakeStorageTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{DB, Schema, Wakes}

  setup do
    db = start_supervised!({DB, path: ":memory:", name: nil})
    :ok = Schema.ensure_all(db)
    %{db: db}
  end

  test "an interrupted job install rolls back and retries without changing legacy roots", %{
    db: db
  } do
    root =
      Wakes.schedule(db, %{
        session_key: "recipient",
        origin: "process:clock",
        prompt: "Scheduled work",
        cron: "*/30 * * * *"
      })

    assert {:ok, [[stamp]]} = DB.query(db, "SELECT shape FROM schema_stamp")
    assert {:ok, installed} = job_objects(db)

    assert Enum.map(installed, fn [type, name, _ddl] -> {type, name} end) ==
             [{"table", "cron_wake_jobs"}, {"index", "cron_wake_jobs_due"}]

    :ok =
      DB.execute(db, """
      DROP TABLE cron_wake_jobs;
      CREATE TABLE cron_wake_jobs_due (collision INTEGER);
      """)

    assert {:error, %MatchError{term: {:error, reason}}} = Schema.install_cron_wake_jobs_v1(db)
    assert reason =~ "cron_wake_jobs_due"
    assert {:ok, [["table", "cron_wake_jobs_due", _ddl]]} = job_objects(db)
    :ok = DB.execute(db, "DROP TABLE cron_wake_jobs_due")

    for _ <- 1..2 do
      assert :ok = Schema.ensure_all(db)
      assert {:ok, ^installed} = job_objects(db)
      assert {:ok, [[0]]} = DB.query(db, "SELECT COUNT(*) FROM cron_wake_jobs")
      assert {:ok, [[^stamp]]} = DB.query(db, "SELECT shape FROM schema_stamp")
      assert {:ok, []} = DB.query(db, "PRAGMA foreign_key_check")

      assert {:ok, [["*/30 * * * *", due_at]]} =
               DB.query(
                 db,
                 """
                 SELECT s.schedule,w.dueAt FROM wakes w
                 JOIN cron_wake_schedules s ON s.wakeId=w.wakeId WHERE w.wakeId=?1
                 """,
                 [root.wake_id]
               )

      assert due_at == root.due_at
    end
  end

  test "an incompatible installed job table rolls back index installation", %{db: db} do
    :ok =
      DB.execute(db, """
      DROP TABLE cron_wake_jobs;
      CREATE TABLE cron_wake_jobs (
        wakeId TEXT NOT NULL PRIMARY KEY REFERENCES wakes(wakeId) ON DELETE CASCADE,
        schedule TEXT NOT NULL,
        nextDueAt INTEGER
      );
      """)

    assert {:ok, [["table", "cron_wake_jobs", _ddl]] = before} = job_objects(db)
    assert {:error, %Schema.ShapeError{message: message}} = Schema.install_cron_wake_jobs_v1(db)
    assert message == "incompatible_wake_storage: unexpected definition of cron_wake_jobs"
    assert {:ok, ^before} = job_objects(db)
  end

  defp job_objects(db) do
    DB.query(
      db,
      """
      SELECT type,name,sql FROM sqlite_schema
      WHERE name IN ('cron_wake_jobs','cron_wake_jobs_due') ORDER BY name
      """
    )
  end
end
