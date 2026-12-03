defmodule Tightbeam.FollowUpDataKindTest do
  # A converted site passes both its closure and the data kind's name; the
  # follow-up data rows setting decides which one a commit stores.
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{DB, Recognition}
  alias Tightbeam.Recognition.RowCommitEffects

  setup do
    previous = Application.fetch_env(:tightbeam, :follow_up_data_rows)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:tightbeam, :follow_up_data_rows, value)
        :error -> Application.delete_env(:tightbeam, :follow_up_data_rows)
      end
    end)

    db = start_supervised!({DB, path: ":memory:", name: nil})
    %{db: db}
  end

  defp closure, do: fn _txn, result -> result end

  test "with the setting off the closure and the other options are stored as before" do
    Application.delete_env(:tightbeam, :follow_up_data_rows)
    callback = closure()

    assert Recognition.follow_up(callback, data_kind: "row-commit-effects") == {callback, []}

    assert Recognition.follow_up(callback,
             data_kind: "row-commit-effects",
             rollback_receipt: true
           ) == {callback, [rollback_receipt: true]}

    Application.put_env(:tightbeam, :follow_up_data_rows, false)
    assert Recognition.follow_up(callback, data_kind: "row-commit-effects") == {callback, []}
  end

  test "with the setting on the named kind is stored instead" do
    Application.put_env(:tightbeam, :follow_up_data_rows, true)

    assert Recognition.follow_up(closure(),
             data_kind: "row-commit-effects",
             rollback_receipt: true
           ) == {RowCommitEffects, [rollback_receipt: true]}
  end

  test "a site that names no kind is unaffected by the setting" do
    callback = closure()
    Application.put_env(:tightbeam, :follow_up_data_rows, true)
    assert Recognition.follow_up(callback, []) == {callback, []}
    assert Recognition.follow_up(callback, id: "x") == {callback, [id: "x"]}
  end

  test "an unknown kind name is refused before anything commits", %{db: db} do
    Application.delete_env(:tightbeam, :follow_up_data_rows)

    assert_raise ArgumentError, ~r/"no-such-kind" is not a registered follow-up kind/, fn ->
      DB.transaction_then(
        db,
        fn txn -> DB.Txn.q(txn, "CREATE TABLE refused_probe(x)") end,
        closure(),
        data_kind: "no-such-kind"
      )
    end

    assert {:ok, []} = DB.query(db, "SELECT name FROM sqlite_master WHERE name='refused_probe'")
  end
end
