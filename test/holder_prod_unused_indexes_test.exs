defmodule Tightbeam.HolderProdUnusedIndexesTest do
  use Tightbeam.TestCase, async: false
  alias Tightbeam.{DB, Schema}
  @marker "holder-prod-unused-indexes-retired/v1"

  setup do
    db = start_supervised!({DB, path: ":memory:", name: nil})
    :ok = ensure_all_schemas(db)
    %{db: db}
  end

  test "fresh and repeated boots leave all three unused indexes absent", %{db: db} do
    assert_absent(db)
    :ok = Schema.ensure_all(db)
    assert_absent(db)
  end

  test "installed predecessor indexes are retired again after rollback recreation", %{db: db} do
    create_old(db)
    :ok = Schema.ensure_all(db)
    assert_absent(db)
    create_old(db)
    :ok = Schema.ensure_all(db)
    assert_absent(db)
  end

  test "interruption restores the earlier indexes and retry completes atomically", %{db: db} do
    create_old(db)

    :ok =
      DB.execute(db, """
      DELETE FROM supervision_liveness_migrations WHERE migrationId='#{@marker}';
      CREATE TRIGGER interrupt_unused_retirement BEFORE INSERT ON supervision_liveness_migrations
      WHEN NEW.migrationId='#{@marker}'
      BEGIN SELECT RAISE(ABORT,'fixture interrupted'); END;
      """)

    assert {:error, _} = Schema.retire_holder_prod_indexes_v1(db)

    for {name, _} <- Schema.unused_holder_prod_indexes() do
      assert {:ok, [[_]]} = DB.query(db, "SELECT sql FROM sqlite_schema WHERE name=?1", [name])
    end

    :ok = DB.execute(db, "DROP TRIGGER interrupt_unused_retirement")
    assert :ok = Schema.retire_holder_prod_indexes_v1(db)
    assert_absent(db)
  end

  test "an unexpected predecessor definition refuses without dropping any index", %{db: db} do
    create_old(db)

    :ok =
      DB.execute(db, """
      DROP INDEX holder_prod_pending_wake;
      CREATE INDEX holder_prod_pending_wake ON wakes(sessionKey);
      """)

    assert {:error, %Schema.ShapeError{}} = Schema.retire_holder_prod_indexes_v1(db)

    for {name, _} <- Schema.unused_holder_prod_indexes() do
      assert {:ok, [[_]]} = DB.query(db, "SELECT sql FROM sqlite_schema WHERE name=?1", [name])
    end
  end

  defp create_old(db) do
    for {_, sql} <- Schema.unused_holder_prod_indexes(), do: assert(:ok = DB.execute(db, sql))
  end

  defp assert_absent(db) do
    for {name, _} <- Schema.unused_holder_prod_indexes() do
      assert {:ok, []} = DB.query(db, "SELECT sql FROM sqlite_schema WHERE name=?1", [name])
    end
  end
end
