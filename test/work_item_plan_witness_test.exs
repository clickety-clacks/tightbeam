defmodule Tightbeam.WorkItemPlanWitnessTest do
  use ExUnit.Case, async: true

  alias Tightbeam.{DB, WorkItems}
  alias Tightbeam.WorkItemPlans.{History, Witness}

  test "committed versions preserve the decisive references and retire without a duplicate edge" do
    db = start_supervised!({DB, path: ":memory:", name: :plan_history_db})
    :ok = WorkItems.ensure_schema(db)
    :ok = WorkItems.ensure_schema(db)

    :ok =
      DB.execute(db, """
      INSERT INTO work_items (id,title,ownerUserId,createdByUser,createdAt)
      VALUES ('widget','Widget','owner','owner',1)
      """)

    entry = review("check", "b")
    first = Witness.reconcile(nil, [entry], &approved/1)

    next =
      Witness.reconcile(first, [entry], fn _ ->
        %{"state" => "contradicted", "attestId" => "changes"}
      end)

    write = fn old, new ->
      {:ok, effects} =
        DB.transaction(db, fn txn ->
          WorkItems.touch_version_in_txn(txn, "widget")
          History.record_in_txn(txn, "widget", plan(old), plan(new))
          DB.take_row_commits(txn)
        end)

      effects
    end

    assert [%{bindings: %{witnessEdge: "gained", workVersion: v1}}] = write.(nil, first)
    assert [] = write.(first, first)
    assert [%{bindings: %{witnessEdge: "lost", workVersion: v2}}] = write.(first, next)
    assert v2 > v1

    read = fn boundary ->
      DB.read_transaction!(db, fn txn ->
        History.page_in_txn(txn, "widget", %{"incarnation" => first["incarnation"]}, boundary, 1)
      end)
    end

    assert %{rows: [[^v2, "ready", "check", _, 1, 1, nil, latest]], has_more_before: true} =
             read.(:latest)

    assert JSON.decode!(latest)["attestId"] == "changes"
    assert [] = write.(next, nil)
    assert %{rows: [[^v2, _, _, _, _, _, ended, _]]} = read.(:latest)
    assert ended > v2

    assert %{rows: [[^v1, _, _, _, _, _, ^v2, original]], has_more_before: false} =
             read.({:before, [v2, "ready", "check"]})

    assert JSON.decode!(original)["attestId"] == "review-check"
    assert JSON.decode!(original)["declaration"] == entry
  end

  defp plan(nil), do: nil
  defp plan(witness), do: %{"steps" => [Map.put(step(witness), "id", "ready")]}

  test "progress and reordering keep the binding, replacement changes only that declaration" do
    a = review("lib", "a")
    b = review("widget", "b")
    c = review("lib", "c")
    first = Witness.reconcile(nil, [a, b], &approved/1)
    moved = Witness.reconcile(first, [b, a], &approved/1)
    assert moved["incarnation"] == first["incarnation"]
    assert moved["results"] == Enum.reverse(first["results"])
    assert {[], []} = Witness.changes(step(first), step(moved))

    next = Witness.reconcile(moved, [c, b], &approved/1)
    [changed, same] = next["results"]
    [original, sibling] = first["results"]
    assert sibling == same
    assert changed["generation"] > original["generation"]
    assert changed["bindingVersion"] > original["bindingVersion"]
    assert {[_], [_]} = Witness.changes(step(moved), step(next))
    assert Witness.edge(moved, next) == nil
  end

  test "withdrawal loses the seal once and a reused id cannot select an old record" do
    a = review("lib", "a")
    b = review("widget", "b")
    first = Witness.reconcile(nil, [a, b], &approved/1)
    assert {"gained", ^first} = Witness.edge(nil, first)

    next =
      Witness.reconcile(first, [a, b], fn
        ^a -> %{"state" => "unknown", "attestId" => "review-a", "reason" => "withdrawn"}
        ^b -> approved(b)
      end)

    assert next["state"] == "unknown"
    assert {"lost", ^first} = Witness.edge(first, next)
    assert Witness.edge(next, next) == nil
    assert {[_], [_]} = Witness.changes(step(first), step(next))

    removed = Witness.reconcile(next, [b], &approved/1)
    readded = Witness.reconcile(removed, [a, b], &approved/1)
    assert hd(readded["results"])["generation"] > hd(first["results"])["generation"]
    assert {[_], []} = Witness.changes(step(removed), nil)
    assert Witness.reconcile(removed, [], &approved/1) == nil
    assert Witness.reconcile(nil, [b], &approved/1)["incarnation"] != first["incarnation"]
  end

  defp step(witness), do: %{"witness" => witness, "confirmations" => []}

  defp review(id, digit) do
    %{
      "id" => id,
      "kind" => "review.verdict",
      "v" => 1,
      "mode" => "current",
      "subject" => %{
        "producerAssignment" => "build",
        "target" => %{
          "commits" => [
            %{"repo" => "github.com/example/#{id}", "commit" => String.duplicate(digit, 40)}
          ]
        }
      },
      "want" => %{"verdict" => "reviewed-clean"}
    }
  end

  defp approved(%{"id" => id}), do: %{"state" => "satisfied", "attestId" => "review-" <> id}
end
