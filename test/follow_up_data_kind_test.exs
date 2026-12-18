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
