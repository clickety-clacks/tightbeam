defmodule Tightbeam.PiReconciliationSchemaTest do
  use Tightbeam.TestCase, async: false
  alias Tightbeam.{DB, Schema}

  setup do
    name = :"pi_schema_#{System.unique_integer([:positive])}"
    start_supervised!({DB, path: ":memory:", name: name})
    %{db: name}
  end

  test "fresh schema admits both Pi providers and survives a second boot", %{db: db} do
    assert :ok = Schema.ensure_all(db)
    assert :ok = Schema.ensure_all(db)

    assert {:ok, [["decision-request-concise-ask-v1"]]} =
             DB.query(db, "SELECT shape FROM schema_stamp")

    assert :ok =
             DB.execute(db, """
             INSERT INTO users(userId,isAdmin,createdAt) VALUES ('owner',1,1);
             INSERT INTO sessions(sessionKey,displayName,ownerUserId,origin,archetype,harness,
               provider,model,host,createdAt,updatedAt)
             VALUES ('pi-go','Pi Go','owner','user:owner','default','pi','opencode_go',
               'opencode-go/gpt-5.6-luna','testhost',1,1),
               ('pi-spark','Pi Spark','owner','user:owner','default','pi','local_openai',
               'spark/qwen3.5-35b','testhost',1,1);
             """)

    assert {:ok, [[2]]} = DB.query(db, "SELECT COUNT(*) FROM sessions")
    assert {:ok, []} = DB.query(db, "PRAGMA foreign_key_check")
  end
end
