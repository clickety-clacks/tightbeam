defmodule Tightbeam.DeployReadinessTest do
  use ExUnit.Case, async: true
  alias Tightbeam.DeployReadiness, as: Ready

  test "observer binds wake, session, assistant role and reply-to identity in real SQL" do
    dir = Path.join(System.tmp_dir!(), "readiness-sql-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    db = Path.join(dir, "state.db")

    {_, 0} =
      System.cmd("sqlite3", [
        db,
        """
        CREATE TABLE turns(seq INTEGER, sessionKey TEXT, wakeId TEXT, messageId TEXT, status TEXT);
        CREATE TABLE messages(id TEXT, sessionKey TEXT, replyToMessageId TEXT, role TEXT, content TEXT);
        INSERT INTO turns VALUES(1,'new-session','new-wake','prompt','delivered');
        INSERT INTO messages VALUES('wrong-session','other','prompt','assistant','DEPLOY READY test');
        INSERT INTO messages VALUES('wrong-turn','new-session','old-prompt','assistant','DEPLOY READY test');
        INSERT INTO messages VALUES('echo','new-session','prompt','user','DEPLOY READY test');
        """
      ])

    assert Ready.observe!(db, "new-session", "wrong-wake") == []
    assert Ready.observe!(db, "other", "new-wake") == []
    assert [%{"replyId" => nil}] = Ready.observe!(db, "new-session", "new-wake")

    {_, 0} =
      System.cmd("sqlite3", [
        db,
        "INSERT INTO messages VALUES('answer','new-session','prompt','assistant','DEPLOY READY test');"
      ])

    assert [%{"replyId" => "answer", "status" => "delivered"}] =
             Ready.observe!(db, "new-session", "new-wake")
  end
end

defmodule Tightbeam.DeployReadinessRuntimeTest do
  # The child-BEAM case runs outside the async phase, where it would share the
  # runner with up to max_cases async modules and test-file compilation.
  use Tightbeam.TestCase, async: false

  @tag :tmp_dir
  test "observer preserves exact reply binding on the composed R1 schema", %{tmp_dir: tmp} do
    Tightbeam.GuardRuntimeFixture.run!(
      tmp,
      "guard_readiness_runtime.exs",
      "guarded-readiness-reply-binding: ok"
    )
  end
end
