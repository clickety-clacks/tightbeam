defmodule Tightbeam.WorkItemPlans.Witness do
  @moduledoc false

  alias Tightbeam.Id

  # An unchanged sibling keeps its own generation. Retain the step counter
  # across partial deletion so reinserting an old id cannot reuse a selector.
  def reconcile(_, [], _resolve), do: nil

  def reconcile(previous, entries, resolve) do
    old = previous || %{"incarnation" => Id.uuid4(), "revision" => 0, "results" => []}
    by_id = Map.new(old["results"], &{&1["id"], &1})
    generation = old["revision"] + 1

    results =
      Enum.map(entries, fn entry ->
        prior = by_id[entry["id"]]
        same = prior && prior["declaration"] == entry
        subject = entry["subject"]

        binding =
          cond do
            is_nil(prior) -> 1
            prior["declaration"]["subject"] == subject -> prior["bindingVersion"]
            true -> prior["bindingVersion"] + 1
          end

        Map.merge(resolve.(entry), %{
          "id" => entry["id"],
          "generation" => if(same, do: prior["generation"], else: generation),
          "bindingVersion" => binding,
          "declaration" => entry
        })
      end)

    changed =
      map_size(by_id) != length(entries) or Enum.any?(results, &(&1["generation"] == generation))

    %{
      "incarnation" => old["incarnation"],
      "revision" => if(changed, do: generation, else: old["revision"]),
      "state" => aggregate(results),
      "results" => results
    }
  end

  defp aggregate(results) do
    Enum.find(~w(stale contradicted unknown awaiting satisfied), fn state ->
      Enum.any?(results, &(&1["state"] == state))
    end)
  end

  # A replacement closes the previous interval even if both results are
  # satisfied. The prior row retains its own declaration and source id.
  def changes(before, after_step) do
    previous = snapshots(before)
    current = snapshots(after_step)

    closed =
      for {key, value} <- previous, current[key] != value, do: key

    opened =
      for {key, value} <- current, previous[key] != value, do: {key, value}

    {closed, opened}
  end

  defp snapshots(%{"witness" => %{"incarnation" => incarnation, "results" => results}} = step) do
    Map.new(results, fn result ->
      key = {incarnation, result["id"], result["generation"], result["bindingVersion"]}
      {key, Map.put(result, "manual", step["confirmations"])}
    end)
  end

  defp snapshots(_), do: %{}

  # This is the only shape exposed on an item or change notice. Receipt
  # references, declarations and actual principals stay on the gateway.
  def summary(witness, reported_at, reported_by) do
    %{
      "v" => 1,
      "incarnation" => witness["incarnation"],
      "reportedAt" => reported_at,
      "reportedBy" => reported_by,
      "state" => witness["state"],
      "results" =>
        Enum.map(witness["results"], fn result ->
          result
          |> Map.take(~w(id generation bindingVersion state reason asOf))
          |> Map.merge(%{"mode" => "current", "authority" => "review", "access" => "check"})
        end)
    }
  end

  def edge(before, after_state) do
    case {satisfied?(before), satisfied?(after_state)} do
      {false, true} -> {"gained", after_state}
      {true, false} -> {"lost", before}
      _ -> nil
    end
  end

  defp satisfied?(%{"state" => "satisfied"}), do: true
  defp satisfied?(_), do: false
end
