defmodule Tightbeam.OrgReadDiagnosticsTest do
  use Tightbeam.TestCase, async: false

  import ExUnit.CaptureLog

  alias Tightbeam.{DB, Model, Org, Schema}

  test "a failed session token lookup logs the database cause and returns nil" do
    db = start_supervised!({DB, path: ":memory:", name: nil})
    token = "secret-looking-session-token"

    log = capture_log(fn -> assert Org.active_session_key_by_cli_token(db, token) == nil end)

    assert log =~ "active session token lookup failed"
    assert log =~ "MatchError"
    assert log =~ "no such table: sessions"
    refute log =~ token
  end

  test "listing sessions logs a malformed override's decode kind and offset" do
    db = start_supervised!({DB, path: ":memory:", name: nil})
    :ok = Schema.ensure_all(db)

    for key <- ["readable", "malformed"] do
      Org.create(db, %{
        session_key: key,
        display_name: key,
        owner_user_id: "owner",
        origin: "user:owner",
        archetype: "default",
        host: "test-host",
        harness: "codex",
        provider: "openai",
        model: Model.new("gpt-5")
      })
    end

    value = "secret-looking-override-value"
    invalid_json = ~s({"token":"#{value}", !})

    assert {:ok, []} =
             DB.query(db, "UPDATE sessions SET overrides=?1 WHERE sessionKey='malformed'", [
               invalid_json
             ])

    log =
      capture_log(fn ->
        assert [%{session_key: "readable"}] = Org.list_for_user(db, "owner", false)
      end)

    assert log =~ "JSON.DecodeError"
    assert log =~ "invalid byte at byte offset #{:binary.match(invalid_json, "!") |> elem(0)}"
    refute log =~ value
    refute log =~ invalid_json
  end
end
