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
  defp prepare, do: fn _txn -> :prepared end

  test "with the setting off the prepare step, closure and other options are used as before" do
    Application.delete_env(:tightbeam, :follow_up_data_rows)
    {callback, step} = {closure(), prepare()}
    view = fn _txn, result -> {result, []} end

    assert Recognition.follow_up(step, callback, data_kind: "row-commit-effects") ==
             {step, callback, []}

    assert Recognition.follow_up(step, callback,
             data_kind: "row-commit-effects",
             data_transitions: view,
             rollback_receipt: true
           ) == {step, callback, [rollback_receipt: true]}

    Application.put_env(:tightbeam, :follow_up_data_rows, false)

    assert Recognition.follow_up(step, callback, data_kind: "row-commit-effects") ==
             {step, callback, []}
  end

  test "with the setting on the named kind is stored instead" do
    Application.put_env(:tightbeam, :follow_up_data_rows, true)

    assert {marked, RowCommitEffects, [rollback_receipt: true]} =
             Recognition.follow_up(prepare(), closure(),
               data_kind: "row-commit-effects",
               rollback_receipt: true
             )

    # The converted site's result is marked for recording; the caller still
    # receives the prepared value.
    assert %Tightbeam.Recognition.Owed{value: :prepared, unbuildable: nil} = marked.(nil)
  end

  test "a site that names no kind is unaffected by the setting" do
    {callback, step} = {closure(), prepare()}
    Application.put_env(:tightbeam, :follow_up_data_rows, true)
    assert Recognition.follow_up(step, callback, []) == {step, callback, []}
    assert Recognition.follow_up(step, callback, id: "x") == {step, callback, [id: "x"]}
  end

  test "transitions from the result are recorded ahead of the commit's, and the caller gets the value",
       %{db: db} do
    Application.put_env(:tightbeam, :follow_up_data_rows, true)
    recorded = %{verb: "recorded", domain: "probe", row_id: 1}
    carried = %{verb: "carried", domain: "probe", row_id: 2}

    step = fn txn ->
      DB.record_row_commit(txn, recorded)
      {:value, [carried]}
    end

    {recording, RowCommitEffects, []} =
      Recognition.follow_up(step, closure(),
        data_kind: "row-commit-effects",
        data_transitions: fn _txn, {value, transitions} -> {value, transitions} end
      )

    assert {:ok, {%Tightbeam.Recognition.Owed{value: :value}, [^carried, ^recorded]}} =
             DB.transaction(db, fn txn ->
               value = recording.(txn)
               {value, DB.take_row_commits(txn)}
             end)
  end

  test "data_transitions without a data kind is refused" do
    assert_raise ArgumentError, ~r/needs a data_kind/, fn ->
      Recognition.follow_up(prepare(), closure(), data_transitions: fn _txn, r -> {r, []} end)
    end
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
