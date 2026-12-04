defmodule Tightbeam.StateResourceFieldOrderTest do
  use ExUnit.Case, async: true

  alias Tightbeam.{D1Read, StateResourceContract}

  # The hand-kept lists the declaration replaced, exactly as they were.
  @replaced_item_field_order %{
    "provider accounts" =>
      ~w(id host provider harness label kind slot loginState loginReason identityKey identityReason enabled signedInAt updatedAt rowVersion),
    "account serving" => ~w(harness host accountId revision reason sinceAt previousAccountId),
    "account limits" =>
      ~w(id accountId identityKey scope observedAt lastObservedAt resetAt resetSource standingId evidenceKind evidenceTurnSeq clearedAt clearCause),
    "work items" =>
      ~w(id title specRefName specRefSha256 isBug ownerUserId state failReason closeReason routingWakeId slateWakeId createdByUser createdBySession createdInTurnSeq createdContextKnown createdAt priority holders started attestCounts verdictCounts effectiveCommitRefs landings waiting running rowVersion),
    "assignments" =>
      ~w(id subject holderKey holderRole holderFallback openedByUser openedBySession openedAt state outcome closedAt closedByUser closedBySession closedByProcess closingAttestId revocationReason workItemId reviewsAssignmentId parentAssignmentId holderHarness holderProvider files effectKind derivedStatus fyi rowVersion),
    "attests" =>
      ~w(id assignmentId kind verdictKind note bySession byUser producer producerCommand byHarness byProvider commitRefs fyi ts rowVersion),
    "wakes" =>
      ~w(wakeId sessionKey targetRole origin prompt consumer dueAt state createdAt firedAt reresolve reresolveSeed reresolveRung conditionKind conditionScope conditionAfterId firedBy creatorSessionKey rumination workItemId assignmentId canceledAt targetGate class classElection deliveryRule digest summon deliveryStatus rowVersion),
    "turns" =>
      ~w(seq sessionKey messageId wakeId origin prompt roleRef roleFallback assignmentId jobRef model thinkingLevel modelContext harness replyAttention status owner adapterGen requestRef error createdAt startedAt endedAt publishedAt triggerSource batchMemberCount accountId accountLabel holdSince holdIncidentId holdFailureClass holdRelease rowVersion),
    "decision requests" =>
      ~w(id kind raiserId raiserSessionKey ownerUserId assignmentId expecterSessionKey expecterUserId lineageRung effortGeneration deadlineWakeId raisedAt deadlineAt statuteName question options context status decision rationale ruledBy ruledAt consumedAt withdrawnBy withdrawnReason withdrawnAt askedOfRole answer answeredBy answeredAt rowVersion),
    "sessions" =>
      ~w(sessionKey displayName kind orderIndex isBuiltIn adopted ownerUserId origin spawnedBy topologyParent handle archetype overrides identityName identityRevision harness provider model thinkingLevel modelContext host clearedThroughSeq state createdAt updatedAt mechanicalStatus runningModel capabilities fyi accountId accountLabel rowVersion),
    "roles" => ~w(name boundSessionKey ownerUserId createdAt updatedAt rowVersion),
    "users" => ~w(userId isAdmin createdAt rowVersion),
    "devices" => ~w(deviceId userId claimedName status platform model createdAt rowVersion),
    "harness processes" => ~w(id host harness pid state createdAt resolvedAt),
    "artifacts" =>
      ~w(artifactId kind title description createdBySession createdByProcess workItemId parentSession originPath contentSha256 recordedMessageId recordedTurnEvidence state home createdAt updatedAt rowVersion),
    "read markers" => ~w(userId scopeKey marker updatedAt rowVersion),
    "transcript messages" =>
      ~w(id seq sessionKey role messageType marker content at sender submitter deviceId clientMessageId replyToMessageId replyToClientMessageId llmVisibleMessageId attachments recordEventIds attentionTier turnSeq turnIncludesHuman isBatchCarrier assignmentId jobRef harness provider model effort context accountId accountLabel rowVersion),
    "tool calls" =>
      ~w(id seq sessionKey turnSeq afterMessageSeq harnessToolCallId title kind toolName status rawInput rawOutput content truncated startedAt endedAt rowVersion),
    "turn events" =>
      ~w(id sessionKey turnSeq turnEventSeq kind messageId toolCallId content toolCall accountId accountLabel rowVersion),
    "condition facts" => ~w(id ts kind scope origin rowVersion),
    "critical state" =>
      ~w(sessionKey reason startedAt expiresAt hardDeadline updatedAt rowVersion),
    "config" => ~w(key value updatedAt rowVersion),
    "host environment" => ~w(host harness name value valuePresent updatedAt rowVersion),
    "hosts" => ~w(host rowVersion),
    "identity" => ~w(name liveRevision state sessionRevisions staleness conflicts rowVersion),
    "kungfu" =>
      ~w(name purpose phrases rootArchetype installedRevision status documents rowVersion)
  }
  @replaced_item_wire_categories %{
    "provider accounts" => %{
      strings:
        ~w(id host provider harness label kind slot loginState loginReason identityKey identityReason),
      integers: ~w(signedInAt updatedAt rowVersion),
      booleans: ~w(enabled),
      nullable: ~w(identityKey identityReason signedInAt)
    },
    "account serving" => %{
      strings: ~w(harness host accountId reason previousAccountId),
      integers: ~w(revision sinceAt),
      booleans: [],
      nullable: ~w(accountId previousAccountId)
    },
    "account limits" => %{
      strings: ~w(id accountId identityKey scope resetSource standingId evidenceKind clearCause),
      integers: ~w(observedAt lastObservedAt resetAt evidenceTurnSeq clearedAt),
      booleans: [],
      nullable: ~w(identityKey resetAt evidenceTurnSeq clearedAt clearCause)
    },
    "work items" => %{
      strings:
        ~w(id title specRefName specRefSha256 ownerUserId state failReason closeReason routingWakeId slateWakeId createdByUser createdBySession),
      integers: ~w(createdInTurnSeq createdAt priority rowVersion),
      booleans: ~w(isBug createdContextKnown started running),
      nullable:
        ~w(specRefName specRefSha256 ownerUserId failReason closeReason routingWakeId slateWakeId createdByUser createdBySession createdInTurnSeq)
    },
    "assignments" => %{
      strings:
        ~w(id subject holderKey holderRole openedByUser openedBySession state outcome closedByUser closedBySession closedByProcess closingAttestId revocationReason workItemId reviewsAssignmentId parentAssignmentId holderHarness holderProvider effectKind derivedStatus),
      integers: ~w(openedAt closedAt rowVersion),
      booleans: ~w(holderFallback),
      nullable:
        ~w(holderRole openedByUser openedBySession outcome closedAt closedByUser closedBySession closedByProcess closingAttestId revocationReason workItemId reviewsAssignmentId parentAssignmentId holderHarness holderProvider)
    },
    "attests" => %{
      strings:
        ~w(id assignmentId kind verdictKind note bySession byUser producer producerCommand byHarness byProvider),
      integers: ~w(ts rowVersion),
      booleans: [],
      nullable:
        ~w(verdictKind note bySession byUser producer producerCommand byHarness byProvider commitRefs)
    },
    "wakes" => %{
      strings:
        ~w(wakeId sessionKey targetRole origin prompt consumer state reresolve reresolveSeed conditionKind conditionScope firedBy creatorSessionKey workItemId assignmentId class classElection deliveryRule deliveryStatus waitReason),
      integers:
        ~w(dueAt createdAt firedAt reresolveRung conditionAfterId canceledAt targetGate rowVersion),
      booleans: ~w(rumination digest summon),
      nullable:
        ~w(targetRole prompt firedAt reresolve reresolveSeed reresolveRung conditionKind conditionScope conditionAfterId firedBy creatorSessionKey workItemId assignmentId canceledAt class classElection deliveryRule deliveryStatus)
    },
    "turns" => %{
      strings:
        ~w(sessionKey messageId wakeId origin prompt roleRef roleFallback assignmentId jobRef model thinkingLevel modelContext harness status owner requestRef error triggerSource holdIncidentId holdFailureClass holdRelease accountId accountLabel),
      integers:
        ~w(seq replyAttention adapterGen createdAt startedAt endedAt publishedAt batchMemberCount holdSince rowVersion),
      booleans: [],
      nullable:
        ~w(messageId wakeId roleRef roleFallback assignmentId jobRef model thinkingLevel modelContext harness owner adapterGen requestRef error startedAt endedAt publishedAt triggerSource batchMemberCount holdIncidentId holdFailureClass)
    },
    "decision requests" => %{
      strings:
        ~w(id kind raiserId raiserSessionKey ownerUserId assignmentId expecterSessionKey expecterUserId deadlineWakeId statuteName question status decision rationale ruledBy withdrawnBy withdrawnReason askedOfRole answer answeredBy returnedBy returnReason),
      integers:
        ~w(lineageRung effortGeneration raisedAt deadlineAt ruledAt consumedAt withdrawnAt answeredAt returnedAt rowVersion),
      booleans: [],
      nullable:
        ~w(raiserId raiserSessionKey ownerUserId assignmentId expecterSessionKey expecterUserId deadlineWakeId statuteName decision rationale ruledBy ruledAt consumedAt withdrawnBy withdrawnReason withdrawnAt askedOfRole answer answeredBy answeredAt returnedBy returnReason returnedAt deadlineAt context)
    },
    "sessions" => %{
      strings:
        ~w(sessionKey displayName kind ownerUserId origin spawnedBy topologyParent handle archetype identityName identityRevision harness provider model thinkingLevel modelContext host state mechanicalStatus accountId accountLabel),
      integers: ~w(orderIndex clearedThroughSeq createdAt updatedAt rowVersion),
      booleans: ~w(isBuiltIn adopted),
      nullable:
        ~w(ownerUserId spawnedBy topologyParent handle identityName identityRevision provider model thinkingLevel modelContext host clearedThroughSeq overrides runningModel)
    },
    "roles" => %{
      strings: ~w(name boundSessionKey ownerUserId),
      integers: ~w(createdAt updatedAt rowVersion),
      booleans: [],
      nullable: ~w(boundSessionKey ownerUserId)
    },
    "users" => %{
      strings: ~w(userId),
      integers: ~w(createdAt rowVersion),
      booleans: ~w(isAdmin),
      nullable: []
    },
    "devices" => %{
      strings: ~w(deviceId userId claimedName status platform model),
      integers: ~w(createdAt rowVersion),
      booleans: [],
      nullable: ~w(claimedName platform model)
    },
    "harness processes" => %{
      strings: ~w(id host harness),
      integers: ~w(pid createdAt resolvedAt),
      booleans: [],
      nullable: ~w(pid resolvedAt)
    },
    "artifacts" => %{
      strings:
        ~w(artifactId kind title description createdBySession createdByProcess workItemId parentSession originPath contentSha256 recordedMessageId recordedTurnEvidence state home),
      integers: ~w(createdAt updatedAt rowVersion),
      booleans: [],
      nullable:
        ~w(description createdBySession createdByProcess parentSession contentSha256 recordedMessageId home)
    },
    "read markers" => %{
      strings: ~w(userId scopeKey),
      integers: ~w(updatedAt rowVersion),
      booleans: [],
      nullable: ~w(marker)
    },
    "transcript messages" => %{
      strings:
        ~w(id sessionKey role messageType content sender deviceId clientMessageId replyToMessageId replyToClientMessageId llmVisibleMessageId assignmentId jobRef harness provider model effort accountId accountLabel),
      integers: ~w(seq at attentionTier turnSeq rowVersion),
      booleans: ~w(turnIncludesHuman isBatchCarrier),
      nullable:
        ~w(sender deviceId clientMessageId replyToMessageId replyToClientMessageId assignmentId jobRef harness provider model effort turnSeq context)
    },
    "tool calls" => %{
      strings: ~w(id sessionKey harnessToolCallId title kind toolName status),
      integers: ~w(seq turnSeq afterMessageSeq startedAt endedAt rowVersion),
      booleans: [],
      nullable: ~w(toolName rawInput rawOutput content endedAt)
    },
    "turn events" => %{
      strings: ~w(id sessionKey kind messageId toolCallId accountId accountLabel),
      integers: ~w(turnSeq turnEventSeq rowVersion),
      booleans: [],
      nullable: ~w(messageId toolCallId content toolCall)
    },
    "condition facts" => %{
      strings: ~w(kind scope origin),
      integers: ~w(id ts rowVersion),
      booleans: [],
      nullable: ~w(scope)
    },
    "critical state" => %{
      strings: ~w(sessionKey reason),
      integers: ~w(startedAt expiresAt hardDeadline updatedAt rowVersion),
      booleans: [],
      nullable: []
    },
    "config" => %{
      strings: ~w(key value),
      integers: ~w(updatedAt rowVersion),
      booleans: [],
      nullable: ~w(value)
    },
    "host environment" => %{
      strings: ~w(host harness name value),
      integers: ~w(updatedAt rowVersion),
      booleans: ~w(valuePresent),
      nullable: ~w(value)
    },
    "hosts" => %{
      strings: ~w(host),
      integers: ~w(rowVersion),
      booleans: [],
      nullable: []
    },
    "identity" => %{
      strings: ~w(name liveRevision state),
      integers: ~w(rowVersion),
      booleans: [],
      nullable: []
    },
    "kungfu" => %{
      strings: ~w(name purpose rootArchetype installedRevision status),
      integers: ~w(rowVersion),
      booleans: [],
      nullable: ~w(installedRevision)
    }
  }
  @replaced_admin_field_order %{
    "config" => ~w(key value updatedAt rowVersion),
    "host environment" => ~w(host harness name value valuePresent updatedAt rowVersion),
    "hosts" => ~w(host rowVersion),
    "users" => ~w(userId isAdmin createdAt rowVersion),
    "identity" => ~w(name liveRevision state sessionRevisions staleness conflicts rowVersion),
    "kungfu" =>
      ~w(name purpose phrases rootArchetype installedRevision status documents rowVersion)
  }
  @replaced_d1_encode_fields %{
    config: ~w(key value updatedAt rowVersion),
    host_environment: ~w(host harness name value valuePresent updatedAt rowVersion),
    hosts: ~w(host rowVersion),
    users: ~w(userId isAdmin createdAt rowVersion),
    identity: ~w(name liveRevision state sessionRevisions staleness conflicts rowVersion),
    kungfu: ~w(name purpose phrases rootArchetype installedRevision status documents rowVersion)
  }

  @replaced_kungfu_fields ~w(name purpose phrases rootArchetype installedRevision status documents rowVersion)

  test "the derived field order equals the one it replaced, resource by resource" do
    order = StateResourceContract.item_field_order()
    assert Enum.sort(Map.keys(order)) == Enum.sort(Map.keys(@replaced_item_field_order))

    for {resource, fields} <- @replaced_item_field_order do
      assert {resource, order[resource]} == {resource, fields}
    end

    assert order == @replaced_item_field_order
    assert StateResourceContract.admin_field_order() == @replaced_admin_field_order
    assert Map.fetch!(order, "kungfu") == @replaced_kungfu_fields
  end

  test "the derived wire categories equal the ones they replaced" do
    categories = StateResourceContract.item_wire_categories()

    for {resource, lists} <- @replaced_item_wire_categories do
      assert {resource, categories[resource]} == {resource, lists}
    end

    assert categories == @replaced_item_wire_categories
  end

  test "each D1 item is encoded in the field order it was before" do
    for {resource, fields} <- @replaced_d1_encode_fields do
      item = Map.new(fields, &{&1, &1})
      expected = "{" <> Enum.map_join(fields, ",", &~s("#{&1}":"#{&1}")) <> "}"
      assert {resource, D1Read.encode(resource, item)} == {resource, expected}
    end
  end

  test "every item name a reader uses is declared, and renaming one fails" do
    alias Tightbeam.StateResourceContract.ItemNameCheck

    declared = Map.keys(StateResourceContract.item_field_order())

    for reader <- [Tightbeam.StateResources, Tightbeam.Wire.Router] do
      names = reader.__item_names__()
      assert "work items" in names
      assert ItemNameCheck.check(names, declared) == :ok
    end

    for name <- [
          "condition facts",
          "roles",
          "provider accounts",
          "account serving",
          "account limits"
        ] do
      assert name in Tightbeam.StateResources.__item_names__()
    end

    # Renaming the work-items item in the declaration alone leaves the readers'
    # "work items" without a field order; the compile-time check refuses it.
    {:ok, packaged} =
      Path.expand("../priv/state_resources.json", __DIR__)
      |> File.read!()
      |> JSON.decode!()
      |> put_in(["resources", "work-items", "itemName"], "work things")
      |> JSON.encode!()
      |> StateResourceContract.parse()

    renamed = Map.keys(StateResourceContract.item_field_order(packaged))

    for reader <- [Tightbeam.StateResources, Tightbeam.Wire.Router] do
      assert ItemNameCheck.check(reader.__item_names__(), renamed) ==
               {:error, ~s("work items" has no field order)}
    end

    # The account serializers name their item only through closed_projection/2.
    for {key, item} <- [
          {"provider accounts", "provider accounts"},
          {"account limits", "account limits"}
        ] do
      {:ok, packaged} =
        Path.expand("../priv/state_resources.json", __DIR__)
        |> File.read!()
        |> JSON.decode!()
        |> put_in(["resources", key, "itemName"], "renamed item")
        |> JSON.encode!()
        |> StateResourceContract.parse()

      renamed = Map.keys(StateResourceContract.item_field_order(packaged))

      assert ItemNameCheck.check(Tightbeam.StateResources.__item_names__(), renamed) ==
               {:error, ~s(#{inspect(item)} has no field order)}
    end
  end

  test "the condition-fact serializer emits exactly the declared fields" do
    row = %{
      "id" => 7,
      "ts" => 1,
      "kind" => "k",
      "scope" => "s",
      "origin" => "o",
      "rowVersion" => 7
    }

    assert Enum.sort(Map.keys(Tightbeam.StateResources.condition_fact(row))) ==
             Enum.sort(Map.fetch!(StateResourceContract.item_field_order(), "condition facts"))
  end

  @valid %{
    "version" => 1,
    "resources" => %{
      "hosts" => %{
        "itemName" => "hosts",
        "fields" => ["host", "rowVersion"],
        "wireCategories" => %{
          "strings" => ["host"],
          "integers" => ["rowVersion"],
          "booleans" => [],
          "nullable" => []
        }
      }
    }
  }

  test "a declaration derives the field order and wire categories" do
    assert {:ok, resources} = parse(@valid)

    assert StateResourceContract.item_field_order(resources) == %{
             "hosts" => ["host", "rowVersion"]
           }

    assert StateResourceContract.item_wire_categories(resources) == %{
             "hosts" => %{strings: ["host"], integers: ["rowVersion"], booleans: [], nullable: []}
           }
  end

  test "a wire shape the reader does not understand is refused and named" do
    hosts = ["resources", "hosts"]
    categories = hosts ++ ["wireCategories"]

    for {change, reason} <- [
          {&update_in(&1, hosts, fn spec -> Map.delete(spec, "wireCategories") end),
           "hosts: fields without wireCategories"},
          {&update_in(&1, hosts, fn spec -> Map.delete(spec, "fields") end),
           "hosts: wireCategories without fields"},
          {&put_in(&1, hosts ++ ["fields"], []), "hosts.fields: name at least one"},
          {&put_in(&1, hosts ++ ["fields"], ["host", "host"]), "hosts.fields: repeated value"},
          {&put_in(&1, hosts ++ ["fields"], ["host_name"]), "not a lowerCamelCase field"},
          {&put_in(&1, categories ++ ["floats"], []), "unknown field(s) floats"},
          {&update_in(&1, categories, fn spec -> Map.delete(spec, "nullable") end),
           "missing field(s) nullable"},
          {&put_in(&1, categories ++ ["booleans"], ["host"]), "host has two types"}
        ] do
      assert {:error, message} = parse(change.(@valid))
      assert message =~ reason
    end
  end

  defp parse(document), do: document |> JSON.encode!() |> StateResourceContract.parse()
end
