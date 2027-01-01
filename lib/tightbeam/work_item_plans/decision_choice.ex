defmodule Tightbeam.WorkItemPlans.DecisionChoice do
  @moduledoc false

  alias Tightbeam.DB.Txn

  def normalize_entry(
        %{
          "id" => id,
          "kind" => "decision.choice",
          "v" => 1,
          "mode" => "occurrence",
          "subject" =>
            %{
              "decisionRequestId" => request,
              "conversationId" => conversation,
              "revision" => revision
            } = subject,
          "want" => %{"choiceId" => choice} = want
        } = entry
      )
      when map_size(entry) == 6 and map_size(subject) == 3 and map_size(want) == 1 and
             is_integer(revision) and revision > 0 do
    if Enum.all?([id, request, conversation, choice], &(is_binary(&1) and String.trim(&1) != "")),
      do: {:ok, entry},
      else: :error
  end

  def normalize_entry(_), do: :error

  # Only a configured installation creates the relay tables. A declaration
  # already admitted can still resolve its recorded occurrence after opt-out.
  def linked?(txn, item, entry) do
    Tightbeam.FeatureFlags.read(:people_messaging_enabled) == true and
      published(txn, item, entry) != nil
  end

  def resolve_in_txn(txn, item, entry) do
    case published(txn, item, entry) do
      [status, _, _, event, at, choice]
      when status in ["ruled", "consumed"] and is_binary(event) and is_integer(at) ->
        if choice == entry["want"]["choiceId"],
          do: result("satisfied", nil, event, at),
          else: result("contradicted", "different_choice", event, at)

      ["open", "open", 1, _, _, _] ->
        result("awaiting", "no_observation")

      [status, _, _, _, _, _] when status in ["withdrawn", "superseded", "open"] ->
        result("unknown", "withdrawn")

      _ ->
        result("unknown", "unavailable")
    end
  end

  # Only the optional relay records a ruled answer for a named speaker.
  # Bind the choice to the delivered operation, even if there is a later
  # local draft. Neither the request's label nor its attribution is evidence.
  defp published(txn, item, %{"subject" => subject, "want" => want}) do
    sql = """
    SELECT d.status,c.state,
           p.remoteRevision=(SELECT MAX(remoteRevision) FROM people_published_revisions
                             WHERE conversation=c.id),
           e.event,d.ruledAt,json_extract(e.payload,'$.content.answer')
    FROM people_conversations c
    JOIN people_published_revisions p ON p.conversation=c.id
    JOIN people_operations o ON o.id=p.operation AND o.conversation=c.id
    JOIN decision_requests d ON d.id=json_extract(o.record,'$.decision_request_id')
    LEFT JOIN assignments a ON a.id=d.assignmentId
    LEFT JOIN people_events e ON e.conversation=c.id AND e.kind='answer'
      AND json_extract(e.payload,'$.remote_revision')=p.remoteRevision
      AND json_extract(e.payload,'$.answer_disposition')='ruled'
      AND json_extract(e.payload,'$.speaker.address')='user:' || d.ownerUserId
      AND d.ruledBy='user:' || d.ownerUserId
      AND EXISTS (SELECT 1 FROM json_each(o.record,'$.choices') choice
                  WHERE json_extract(choice.value,'$.id')=json_extract(e.payload,'$.content.answer')
                    AND json_extract(choice.value,'$.label')=d.decision)
    WHERE c.id=?1 AND p.revision=?2 AND d.id=?3 AND d.kind='operator'
      AND json_extract(d.context,'$.workItemId')=?4
      AND (a.workItemId IS NULL OR a.workItemId=?4)
      AND json_extract(o.record,'$.work_item_id')=?4
      AND json_extract(o.record,'$.answer_rule.kind')='named'
      AND json_extract(o.record,'$.answer_rule.address')='user:' || d.ownerUserId
      AND EXISTS (SELECT 1 FROM json_each(o.record,'$.choices') choice
                  WHERE json_extract(choice.value,'$.id')=?5)
    """

    params = [
      subject["conversationId"],
      subject["revision"],
      subject["decisionRequestId"],
      item,
      want["choiceId"]
    ]

    case Txn.q(txn, sql, params) do
      [row] -> row
      _ -> nil
    end
  end

  defp result(state, reason, event \\ nil, at \\ nil),
    do: %{"state" => state, "reason" => reason, "eventId" => event, "asOf" => at}
end
