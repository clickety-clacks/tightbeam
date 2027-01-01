defmodule Tightbeam.WorkItemPlans.ArtifactDigest do
  @moduledoc false

  alias Tightbeam.Artifacts

  def normalize_entry(
        %{
          "id" => id,
          "kind" => "artifact.digest",
          "v" => 1,
          "mode" => "current",
          "subject" => %{"producerAssignment" => producer, "artifactId" => artifact} = subject,
          "want" => %{"sha256" => digest} = want
        } = entry
      )
      when map_size(entry) == 6 and map_size(subject) == 2 and map_size(want) == 1 and
             is_binary(digest) do
    if Enum.all?([id, producer, artifact], &(is_binary(&1) and String.trim(&1) != "")) and
         Regex.match?(~r/\A[0-9a-fA-F]{64}\z/, digest),
       do: {:ok, put_in(entry, ["want", "sha256"], String.downcase(digest))},
       else: :error
  end

  def normalize_entry(_), do: :error

  def linked?(txn, item, %{"subject" => subject}) do
    producer = subject["producerAssignment"]

    match?(
      %{work_item_id: ^item, produced_by_assignment_id: ^producer},
      Artifacts.get_in_txn(txn, subject["artifactId"])
    )
  end

  # A plan edit cannot measure bytes. Only a read through existing custody
  # supplies a result. Preserve the reading across unrelated plan edits.
  def resolve(entry, %{"declaration" => entry} = prior, nil), do: prior

  def resolve(entry, prior, nil) do
    waiting = %{"state" => "awaiting", "reason" => "no_observation", "asOf" => nil}

    if prior["declaration"]["subject"] == entry["subject"],
      do: Map.merge(waiting, Map.take(prior, ["binding"])),
      else: waiting
  end

  def resolve(_entry, %{"reason" => "withdrawn"} = prior, %{sha256: nil, reason: "withdrawn"}),
    do: prior

  def resolve(entry, prior, reading) do
    wanted = entry["want"]["sha256"]
    actual = reading.sha256

    {state, reason} =
      cond do
        is_nil(actual) -> {"unknown", reading.reason}
        actual != wanted && prior["matched"] -> {"stale", "bytes_changed"}
        actual != wanted -> {"contradicted", "different_digest"}
        reading.conflict -> {"unknown", "conflicting"}
        true -> {"satisfied", nil}
      end

    %{
      "state" => state,
      "reason" => reason,
      "asOf" => reading.at,
      "source" => reading.source,
      "sha256" => actual,
      "binding" => actual || prior["binding"],
      "matched" => state == "satisfied" or prior["matched"] == true
    }
  end
end
