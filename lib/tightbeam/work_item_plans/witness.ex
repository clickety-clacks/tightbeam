defmodule Tightbeam.WorkItemPlans.Witness do
  @moduledoc false

  alias Tightbeam.Id
  alias Tightbeam.WorkItemPlans.{ArtifactDigest, DecisionChoice, FixedReview}

  # Normalize once, before comparing the declaration with a previous version.
  def normalize(entries) when is_list(entries) do
    Enum.reduce_while(entries, {:ok, []}, fn entry, {:ok, acc} ->
      with {:ok, normalized} <- normalize_entry(entry),
           false <- Enum.any?(acc, &(&1["id"] == normalized["id"])) do
        {:cont, {:ok, [normalized | acc]}}
      else
        _ -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, reversed} -> {:ok, Enum.reverse(reversed)}
      :error -> :error
    end
  end

  def normalize(_), do: :error

  defp normalize_entry(
         %{
           "id" => id,
           "v" => 1,
           "kind" => "adapter.tool",
           "mode" => "occurrence",
           "subject" =>
             %{"sessionKey" => session, "turnSeq" => turn, "harnessToolCallId" => call} = subject,
           "want" => %{"reportedStatus" => status} = want
         } = entry
       )
       when map_size(entry) == 6 and map_size(subject) == 3 and is_integer(turn) and turn > 0 and
              status in ["completed", "failed"] do
    with true <- Enum.all?([id, session, call], &(is_binary(&1) and String.trim(&1) != "")),
         true <- map_size(want) == 1 or (map_size(want) == 2 and is_integer(want["exitCode"])) do
      {:ok, entry}
    else
      _ -> :error
    end
  end

  defp normalize_entry(%{"kind" => "decision.choice"} = entry),
    do: DecisionChoice.normalize_entry(entry)

  defp normalize_entry(%{"kind" => "artifact.digest"} = entry),
    do: ArtifactDigest.normalize_entry(entry)

  defp normalize_entry(entry), do: FixedReview.normalize_entry(entry)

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
        result = resolve.(entry)

        rebound =
          prior["declaration"]["subject"] != entry["subject"] or
            (prior["binding"] != nil and prior["binding"] != result["binding"])

        Map.merge(result, %{
          "id" => entry["id"],
          "generation" => if(same, do: prior["generation"], else: generation),
          "bindingVersion" => (prior["bindingVersion"] || 0) + if(rebound, do: 1, else: 0),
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

  defp authority("review.verdict"), do: "review"
  defp authority("review.pull"), do: "review"
  defp authority("adapter.tool"), do: "adapter"
  defp authority("command.receipt"), do: "runner"
  defp authority("artifact.digest"), do: "artifact"
  defp authority("decision.choice"), do: "decision"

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
          declaration = result["declaration"]

          result
          |> Map.take(~w(id generation bindingVersion state reason asOf))
          |> Map.merge(%{
            "mode" => declaration["mode"],
            "authority" => authority(declaration["kind"]),
            "access" => "check"
          })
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
