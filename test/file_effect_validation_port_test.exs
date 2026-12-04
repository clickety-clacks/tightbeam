defmodule Tightbeam.FileEffectValidationPortTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{
    ArtifactBlobStore,
    ArtifactContent,
    AttestEvidence,
    DB,
    FileEffectEvidence,
    Gateway,
    Mementos,
    Model,
    OperationalEvidence,
    Org,
    Placement,
    Rules,
    Schema
  }

  setup do
    db = start_supervised!({DB, path: ":memory:", name: nil})
    :ok = Schema.ensure_all(db)
    :ok = ArtifactContent.ensure_schema(db)

    {:ok, _} =
      DB.query(
        db,
        "INSERT INTO users(userId,isAdmin,createdAt) VALUES('owner',0,1)"
      )

    main =
      Org.create(db, %{
        session_key: Org.personal_session_key("owner"),
        display_name: "Main",
        kind: "main",
        owner_user_id: "owner",
        origin: "user:owner",
        archetype: "default",
        host: Placement.local_host_name(),
        harness: "codex",
        provider: "openai",
        model: Model.new("fable")
      })

    holder =
      Org.create(db, %{
        session_key: "agent:file-holder",
        display_name: "Holder",
        owner_user_id: "owner",
        origin: "user:owner",
        spawned_by: main.session_key,
        archetype: "default",
        host: Placement.local_host_name(),
        harness: "codex",
        provider: "openai",
        model: Model.new("fable")
      })

    handlers = Gateway.handlers(%{db: db, wake_tick_ms: 1_000})

    item =
      handlers["work-item-create"].(%{
        principal: {:user, "owner"},
        origin: "user:owner",
        params: %{title: "Captured file result"}
      })

    assignment_id = "asg_file_result"

    {:ok, _} =
      DB.query(
        db,
        "INSERT INTO assignments(id,subject,holderKey,openedBySession,openedAt,workItemId) VALUES(?1,'Record file result',?2,?3,1,?4)",
        [assignment_id, holder.session_key, main.session_key, item.id]
      )

    %{
      db: db,
      handlers: handlers,
      item_id: item.id,
      assignment_id: assignment_id,
      holder: holder.session_key
    }
  end

  test "captured public artifacts validate one exact file pointer", ctx do
    before = capture(ctx, "old bytes")
    after_file = capture(ctx, "new bytes")
    observation = capture(ctx, "observed new bytes")
    manifest = capture(ctx, manifest(ctx, before, after_file, observation) |> JSON.encode!())
    pointer = "file-evidence/v1:#{manifest.id}:#{manifest.hash}"

    prepared = Tightbeam.ArtifactEvidence.prepare(ctx.db, proof_call(ctx, manifest, pointer))

    assert {:ok, result} =
             DB.transaction(ctx.db, fn txn ->
               FileEffectEvidence.validate!(
                 txn,
                 prepared,
                 "example/evidence",
                 "revision"
               )
             end)

    assert result.assignment_id == ctx.assignment_id
    assert result.comparison_value == pointer
    assert result.after.sha256 == after_file.hash
    assert [%{scope: "disk-bytes", author: author}] = result.observation_authors
    assert author == ctx.holder
  end

  test "pinned evidence keeps the filesystem error in the log when its blob is missing", ctx do
    root = Path.join(System.tmp_dir!(), "evidence-blobs-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(root) end)

    store =
      start_supervised!(
        {ArtifactBlobStore,
         root: root, disk_space: fn _ -> {:ok, 2_000, 1_000} end, floor_bytes: 0, floor_percent: 0}
      )

    handlers =
      Gateway.handlers(%{db: ctx.db, artifact_blob_store: store, artifact_blob_root: root})

    %{id: id, hash: hash} = artifact = capture(%{ctx | handlers: handlers}, "pinned bytes")
    assert {:ok, %{home: blob_path}} = ArtifactBlobStore.inspect_blob(root, hash, 0)
    File.rm!(blob_path)

    call =
      proof_call(ctx, artifact, "unused")
      |> Map.put(:artifact_evidence_config, %{artifact_blob_root: root})

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert %{artifact_evidence: %{^id => nil}} =
                 Tightbeam.ArtifactEvidence.prepare(ctx.db, call)
      end)

    assert log =~ "Pinned artifact read failed (enoent): #{:file.format_error(:enoent)}"
    refute log =~ root
  end

  test "verification identifies a tombstone instead of reporting corrupt captured bytes", ctx do
    root =
      Path.join(System.tmp_dir!(), "tombstoned-evidence-#{System.unique_integer([:positive])}")

    on_exit(fn -> File.rm_rf!(root) end)

    store =
      start_supervised!(
        {ArtifactBlobStore,
         root: root,
         floor_bytes: 0,
         floor_percent: 0,
         disk_space: fn _ -> {:ok, 20_000, 10_000} end}
      )

    handlers =
      Gateway.handlers(%{db: ctx.db, artifact_blob_store: store, artifact_blob_root: root})

    artifact = capture(%{ctx | handlers: handlers}, "pinned evidence")

    {:ok, metadata} =
      ArtifactBlobStore.tombstone(store, artifact.hash, "fixture", "no longer retained")

    call =
      proof_call(ctx, artifact, "unused")
      |> Map.put(:artifact_evidence_config, %{artifact_blob_root: root})

    prepared = Tightbeam.ArtifactEvidence.prepare(ctx.db, call)
    row = Tightbeam.Artifacts.get(ctx.db, artifact.id)
    error = assert_raise Mementos.Refusal, fn -> Tightbeam.ArtifactEvidence.get(prepared, row) end
    assert error.code == "artifact_tombstoned"
    assert error.message == "tombstoned: no longer retained (fixture, #{metadata["when"]})"
    refute error.message =~ "sha256"
  end

  test "wrong supporting hash and uncaptured bytes refuse with the failed relation", ctx do
    before = capture(ctx, "old bytes")
    after_file = capture(ctx, "new bytes")
    observation = capture(ctx, "observed new bytes")

    changed =
      manifest(ctx, before, after_file, observation)
      |> put_in(["after", "sha256"], String.duplicate("0", 64))
      |> JSON.encode!()
      |> then(&capture(ctx, &1))

    changed_pointer = "file-evidence/v1:#{changed.id}:#{changed.hash}"

    prepared =
      Tightbeam.ArtifactEvidence.prepare(ctx.db, proof_call(ctx, changed, changed_pointer))

    assert {:error, %Mementos.Refusal{code: "file_effect_evidence_invalid", message: message}} =
             DB.transaction(ctx.db, fn txn ->
               FileEffectEvidence.validate!(
                 txn,
                 prepared,
                 "example/evidence",
                 "revision"
               )
             end)

    assert message =~ "after"

    metadata = capture(ctx, nil)

    uncaptured_manifest =
      manifest(ctx, %{before | id: metadata.id}, after_file, observation)
      |> JSON.encode!()
      |> then(&capture(ctx, &1))

    uncaptured_pointer = "file-evidence/v1:#{uncaptured_manifest.id}:#{uncaptured_manifest.hash}"

    prepared =
      Tightbeam.ArtifactEvidence.prepare(
        ctx.db,
        proof_call(ctx, uncaptured_manifest, uncaptured_pointer)
      )

    assert {:error, %Mementos.Refusal{code: "file_effect_evidence_unavailable", message: message}} =
             DB.transaction(ctx.db, fn txn ->
               FileEffectEvidence.validate!(
                 txn,
                 prepared,
                 "example/evidence",
                 "revision"
               )
             end)

    assert message =~ metadata.id
  end

  test "operational evidence requires the original holder and states byte differences as facts",
       ctx do
    captured = capture(ctx, "operation and observed result")

    call = %{
      principal: {:session, ctx.holder},
      params: %{
        assignment_id: ctx.assignment_id,
        artifact_id: captured.id,
        content_sha256: captured.hash
      }
    }

    validate = fn candidate ->
      candidate = candidate |> put_in([:params, :verdict_kind], "verified")
      candidate = Tightbeam.ArtifactEvidence.prepare(ctx.db, candidate)
      DB.transaction(ctx.db, fn txn -> OperationalEvidence.validate!(txn, candidate) end)
    end

    assert {:ok, {%{assignment_id: assignment_id, artifact_id: artifact_id, sha256: digest}, []}} =
             validate.(call)

    assert {assignment_id, artifact_id, digest} == {ctx.assignment_id, captured.id, captured.hash}

    zeros = String.duplicate("0", 64)
    wrong = put_in(call, [:params, :content_sha256], zeros)

    assert {:ok, {%{artifact_id: ^artifact_id, sha256: ^zeros}, wrong_facts}} = validate.(wrong)

    assert wrong_facts == [
             "the captured bytes of artifact #{captured.id} have sha256 #{captured.hash}; " <>
               "this verdict cites #{zeros}"
           ]

    metadata = capture(ctx, nil)
    uncaptured = put_in(call, [:params, :artifact_id], metadata.id)

    assert {:ok, {%{artifact_id: uncaptured_id}, uncaptured_facts}} = validate.(uncaptured)
    assert uncaptured_id == metadata.id

    assert uncaptured_facts == [
             "artifact #{metadata.id} has no captured content, so its sha256 was not " <>
               "compared with its bytes"
           ]

    # An unknown artifact, a malformed digest, and a card the caller does not
    # hold as an open producing assignment still refuse.
    assert {:error, %Mementos.Refusal{code: "content_not_captured"}} =
             validate.(put_in(call, [:params, :artifact_id], "art_missing"))

    assert {:error, %Mementos.Refusal{code: "operational_evidence_invalid"}} =
             validate.(put_in(call, [:params, :content_sha256], "not-a-digest"))

    another = put_in(call, [:params, :assignment_id], "another-assignment")

    assert {:error, %Mementos.Refusal{code: "operational_evidence_invalid"}} =
             validate.(another)
  end

  test "attest policy selects captured operational evidence from stored assignment scope and states an unchecked route",
       ctx do
    {:ok, _} =
      DB.query(
        ctx.db,
        "INSERT INTO assignment_effects(assignmentId,effectKind) VALUES(?1,'live_mutation')",
        [ctx.assignment_id]
      )

    captured = capture(ctx, "operation and observed result")

    call = %{
      verb: "attest",
      principal: {:session, ctx.holder},
      origin: ctx.holder,
      params: %{
        assignment_id: ctx.assignment_id,
        kind: "verdict",
        verdict_kind: "verified",
        artifact_id: captured.id,
        content_sha256: captured.hash
      }
    }

    policy = %{
      name: "operation-evidence",
      archetypes: ["*"],
      purpose: "attest-operational-evidence",
      source: "test-policy",
      conditions: [
        %{fact: "assignment.effect_kind", op: "eq", value: "live_mutation"},
        %{fact: "assignment.declared_files_present", op: "eq", value: false}
      ]
    }

    snapshot = Rules.effective_snapshot() |> Map.put(:policies, [policy])

    prepare = fn candidate ->
      candidate = Tightbeam.ArtifactEvidence.prepare(ctx.db, candidate)

      DB.transaction(ctx.db, fn txn ->
        Rules.with_snapshot(snapshot, fn -> AttestEvidence.prepare_in_txn!(txn, candidate) end)
      end)
    end

    assert {:ok, %{validated_operational_evidence: %{artifact_id: artifact_id}} = selected} =
             prepare.(call)

    assert artifact_id == captured.id
    refute Map.has_key?(selected, :fyi)

    missing = put_in(call, [:params, :artifact_id], nil)

    assert {:error,
            %Mementos.Refusal{
              code: "operational_evidence_invalid",
              message: "artifactId and contentSha256 are required together"
            }} = prepare.(missing)

    {:ok, _} =
      DB.query(
        ctx.db,
        "INSERT INTO assignment_files(assignmentId,path) VALUES(?1,'notes/result.md')",
        [ctx.assignment_id]
      )

    overbroad_policy = %{
      policy
      | conditions: [%{fact: "assignment.effect_kind", op: "eq", value: "live_mutation"}]
    }

    overbroad = Map.put(snapshot, :policies, [overbroad_policy])

    # With declared files the artifact leaves the operational route: the pair is
    # kept unchecked and an FYI says why.
    unchecked_fyi = [
      "FYI: the artifact on this verdict was not checked as operational evidence because " <>
        "declared files are present for this assignment; decide for yourself whether that is acceptable"
    ]

    call = Tightbeam.ArtifactEvidence.prepare(ctx.db, call)

    assert {:ok, overbroad_prepared} =
             DB.transaction(ctx.db, fn txn ->
               Rules.with_snapshot(overbroad, fn -> AttestEvidence.prepare_in_txn!(txn, call) end)
             end)

    assert overbroad_prepared.fyi == unchecked_fyi
    refute Map.has_key?(overbroad_prepared, :validated_operational_evidence)

    assert {overbroad_prepared.params.artifact_id, overbroad_prepared.params.content_sha256} ==
             {captured.id, captured.hash}

    replacement = Map.put(overbroad, :active_admission_contract, %{"attest" => "replacement"})

    assert {:ok, replacement_prepared} =
             DB.transaction(ctx.db, fn txn ->
               Rules.with_snapshot(replacement, fn ->
                 AttestEvidence.prepare_in_txn!(txn, call)
               end)
             end)

    assert replacement_prepared.fyi == unchecked_fyi
    refute Map.has_key?(replacement_prepared, :validated_operational_evidence)

    file_policy = %{
      name: "file-evidence",
      archetypes: ["*"],
      purpose: "attest-file-effect-evidence",
      source: "test-policy",
      evidence_memento: "example/evidence",
      conditions: [%{fact: "assignment.declared_files_present", op: "eq", value: true}]
    }

    legacy_with_file_policy =
      overbroad
      |> Map.put(:revision, "revision")
      |> Map.put(:policies, [overbroad_policy, file_policy])
      |> Map.put(:declarations, %{
        revision: "revision",
        names: %{
          "example/evidence" => %{
            name: "evidence",
            qualified: "example/evidence",
            records: ["attest"],
            many: true
          }
        }
      })

    manifest_call =
      put_in(call, [:params, :mementos], [
        {"example/evidence", ["file-evidence/v1:#{captured.id}:#{captured.hash}"]}
      ])

    manifest_call = Tightbeam.ArtifactEvidence.prepare(ctx.db, manifest_call)

    assert {:ok, legacy_prepared} =
             DB.transaction(ctx.db, fn txn ->
               Rules.with_snapshot(legacy_with_file_policy, fn ->
                 AttestEvidence.prepare_in_txn!(txn, manifest_call)
               end)
             end)

    assert legacy_prepared.fyi == unchecked_fyi
    refute Map.has_key?(legacy_prepared, :validated_operational_evidence)
    refute Map.has_key?(legacy_prepared, :validated_file_effect)
  end

  test "replacement file selection derives the comparison from captured manifest bytes; legacy states it unchecked",
       ctx do
    {:ok, _} =
      DB.query(
        ctx.db,
        "INSERT INTO assignment_files(assignmentId,path) VALUES(?1,'notes/result.md')",
        [ctx.assignment_id]
      )

    before = capture(ctx, "old bytes")
    after_file = capture(ctx, "new bytes")
    observation = capture(ctx, "observed new bytes")
    manifest = capture(ctx, manifest(ctx, before, after_file, observation) |> JSON.encode!())
    pointer = "file-evidence/v1:#{manifest.id}:#{manifest.hash}"

    policy = %{
      name: "a-file",
      archetypes: ["*"],
      purpose: "attest-file-effect-evidence",
      source: "test-policy",
      evidence_memento: "example/evidence",
      conditions: [%{fact: "assignment.declared_files_present", op: "eq", value: true}]
    }

    other_policy = %{policy | name: "b-file", evidence_memento: "example/other"}

    snapshot =
      Rules.effective_snapshot()
      |> Map.put(:revision, "revision")
      |> Map.put(:policies, [other_policy, policy])
      |> Map.put(:active_admission_contract, %{"attest" => "replacement"})
      |> Map.put(:declarations, %{
        revision: "revision",
        names: %{
          "example/evidence" => %{
            name: "evidence",
            qualified: "example/evidence",
            records: ["attest"],
            many: true
          },
          "example/other" => %{
            name: "other",
            qualified: "example/other",
            records: ["attest"],
            many: true
          }
        }
      })

    call = %{
      verb: "attest",
      principal: {:session, ctx.holder},
      origin: ctx.holder,
      params: %{
        assignment_id: ctx.assignment_id,
        kind: "verdict",
        verdict_kind: "verified",
        artifact_id: manifest.id,
        verdict_kind: "verified",
        content_sha256: manifest.hash,
        mementos: [{"example/evidence", [pointer, "observation:disk-only"]}]
      }
    }

    prepare = fn candidate, selected ->
      candidate = Tightbeam.ArtifactEvidence.prepare(ctx.db, candidate)

      DB.transaction(ctx.db, fn txn ->
        Rules.with_snapshot(selected, fn -> AttestEvidence.prepare_in_txn!(txn, candidate) end)
      end)
    end

    assert {:ok, prepared} = prepare.(call, snapshot)
    refute Map.has_key?(prepared, :fyi)
    assert prepared.file_effect_manifest.valid
    assert prepared.memento_comparison_value == pointer
    assert prepared.validated_file_effect.after.sha256 == after_file.hash

    wrong_name = put_in(call, [:params, :mementos], [{"example/other", [pointer]}])

    assert {:error, %Mementos.Refusal{code: "file_effect_evidence_invalid"}} =
             prepare.(wrong_name, snapshot)

    legacy = put_in(snapshot, [:active_admission_contract, "attest"], "legacy")

    # Outside the replacement phase the manifest is not compared; the pair is
    # kept and an FYI says it was not checked.
    assert {:ok, legacy_prepared} = prepare.(call, legacy)

    assert legacy_prepared.fyi == [
             "FYI: the artifact on this verdict was not checked as operational evidence because " <>
               "declared files are present for this assignment; decide for yourself whether that is acceptable"
           ]

    refute Map.has_key?(legacy_prepared, :validated_file_effect)
    refute Map.has_key?(legacy_prepared, :file_effect_manifest)
    refute Map.has_key?(legacy_prepared, :memento_comparison_value)
  end

  test "attached non-code artifact is retained without a selected operational policy", ctx do
    assert Rules.active_admission_contract("attest") == "legacy"

    {:ok, _} =
      DB.query(
        ctx.db,
        "INSERT INTO assignment_effects(assignmentId,effectKind) VALUES(?1,'live_mutation')",
        [ctx.assignment_id]
      )

    captured = capture(ctx, "operation and observed result")
    snapshot = Rules.effective_snapshot() |> Map.put(:policies, [])

    call = %{
      verb: "attest",
      principal: {:session, ctx.holder},
      session_key: ctx.holder,
      origin: ctx.holder,
      rules_prechecked: true,
      params: %{
        assignment_id: ctx.assignment_id,
        kind: "verdict",
        verdict_kind: "verified",
        artifact_id: captured.id,
        content_sha256: captured.hash
      }
    }

    assert :none =
             Rules.with_snapshot(snapshot, fn ->
               Rules.select_policy(ctx.db, "attest-operational-evidence", call)
             end)

    file = fn candidate ->
      Rules.with_snapshot(snapshot, fn -> ctx.handlers["attest"].(candidate) end)
    end

    verified = file.(call)

    assert %{
             attest: %{
               verdictKind: "verified",
               artifactId: artifact_id,
               contentSha256: digest,
               commitRefs: nil
             }
           } = verified

    assert artifact_id == captured.id
    assert digest == captured.hash

    assert {:ok, [[^artifact_id, ^digest]]} =
             DB.query(
               ctx.db,
               "SELECT artifactId,contentSha256 FROM attests WHERE id=?1",
               [verified.attest.id]
             )

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT count(*) FROM attests WHERE assignmentId=?1 AND artifactId=?2 AND contentSha256=?3",
               [ctx.assignment_id, artifact_id, digest]
             )
  end

  test "a captured artifact does not replace code commit refs: the verdict carries an FYI", ctx do
    captured = capture(ctx, "code result")
    snapshot = Rules.effective_snapshot() |> Map.put(:policies, [])

    call = %{
      verb: "attest",
      principal: {:session, ctx.holder},
      session_key: ctx.holder,
      origin: ctx.holder,
      rules_prechecked: true,
      params: %{
        assignment_id: ctx.assignment_id,
        kind: "verdict",
        verdict_kind: "verified",
        artifact_id: captured.id,
        content_sha256: captured.hash
      }
    }

    file = fn candidate ->
      Rules.with_snapshot(snapshot, fn -> ctx.handlers["attest"].(candidate) end)
    end

    # Half an evidence pair still refuses and records nothing.
    assert %{code: "invalid_revision_binding"} =
             file.(put_in(call, [:params, :content_sha256], nil))

    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT count(*) FROM attests WHERE assignmentId=?1", [
               ctx.assignment_id
             ])

    expected_fyi = [
      "FYI: this verified verdict carries no commit refs; decide for yourself whether that is acceptable"
    ]

    assert %{attest: %{id: attest_id, commitRefs: nil} = attest, fyi: ^expected_fyi} =
             file.(call)

    assert {attest.artifactId, attest.contentSha256} == {captured.id, captured.hash}
    assert attest.fyi == expected_fyi

    assert [%{id: ^attest_id, fyi: ^expected_fyi}] =
             Tightbeam.Assignments.list_attests(ctx.db, ctx.assignment_id)
  end

  test "legacy code remains outside operational evidence under an overbroad policy", ctx do
    captured = capture(ctx, "code operation and observed result")

    policy = %{
      name: "overbroad-operational",
      archetypes: ["*"],
      purpose: "attest-operational-evidence",
      source: "test-policy",
      conditions: [%{fact: "assignment.effect_kind", op: "eq", value: "code"}]
    }

    snapshot = Rules.effective_snapshot() |> Map.put(:policies, [policy])

    call = %{
      verb: "attest",
      principal: {:session, ctx.holder},
      origin: ctx.holder,
      params: %{
        assignment_id: ctx.assignment_id,
        kind: "verdict",
        verdict_kind: "verified",
        artifact_id: captured.id,
        content_sha256: captured.hash
      }
    }

    assert {:ok, prepared} =
             DB.transaction(ctx.db, fn txn ->
               Rules.with_snapshot(snapshot, fn -> AttestEvidence.prepare_in_txn!(txn, call) end)
             end)

    refute Map.has_key?(prepared, :validated_operational_evidence)
    assert prepared.params.artifact_id == captured.id
    assert prepared.params.content_sha256 == captured.hash
  end

  test "a lifecycle attest writes declared metadata with its attest row", ctx do
    snapshot =
      Rules.effective_snapshot()
      |> Map.put(:revision, "revision")
      |> Map.put(:declarations, %{
        revision: "revision",
        names: %{
          "example/progress" => %{
            name: "progress",
            qualified: "example/progress",
            records: ["attest"],
            many: false
          }
        }
      })

    call = %{
      verb: "attest",
      principal: {:session, ctx.holder},
      session_key: ctx.holder,
      origin: ctx.holder,
      rules_prechecked: true,
      params: %{
        assignment_id: ctx.assignment_id,
        kind: "progress",
        note: "Observed progress",
        mementos: [{"example/progress", ["observed"]}]
      }
    }

    file = fn candidate ->
      Rules.with_snapshot(snapshot, fn -> ctx.handlers["attest"].(candidate) end)
    end

    assert %{code: "unknown_memento"} =
             file.(put_in(call, [:params, :mementos], [{"example/missing", ["observed"]}]))

    assert {:ok, [[0]]} = DB.query(ctx.db, "SELECT count(*) FROM attests")

    assert %{attest: %{id: attest_id}} = file.(call)
    assert Mementos.current(ctx.db, "attest", attest_id, "example/progress") == ["observed"]
  end

  test "verified accepts artifact-only evidence without git refs and records an empty claim with an FYI",
       ctx do
    {:ok, _} =
      DB.query(
        ctx.db,
        "INSERT INTO assignment_effects(assignmentId,effectKind) VALUES(?1,'policy')",
        [
          ctx.assignment_id
        ]
      )

    policy = %{
      name: "operation-evidence",
      archetypes: ["*"],
      purpose: "attest-operational-evidence",
      source: "test-policy",
      conditions: [
        %{fact: "assignment.effect_kind", op: "eq", value: "live_mutation"},
        %{fact: "assignment.declared_files_present", op: "eq", value: false}
      ]
    }

    snapshot = Rules.effective_snapshot() |> Map.put(:policies, [policy])

    call = %{
      verb: "attest",
      principal: {:session, ctx.holder},
      session_key: ctx.holder,
      origin: ctx.holder,
      params: %{
        assignment_id: ctx.assignment_id,
        kind: "verdict",
        verdict_kind: "verified"
      }
    }

    file = fn candidate ->
      Rules.with_snapshot(snapshot, fn -> ctx.handlers["attest"].(candidate) end)
    end

    no_refs_fyi = [
      "FYI: this verified verdict carries no commit refs; decide for yourself whether that is acceptable"
    ]

    assert %{attest: %{id: empty_id, commitRefs: nil, artifactId: nil}, fyi: ^no_refs_fyi} =
             file.(call)

    assert %{attest: %{id: empty_refs_id, artifactId: nil}, fyi: ^no_refs_fyi} =
             file.(put_in(call, [:params, :commit_refs], []))

    {:ok, _} =
      DB.query(
        ctx.db,
        "UPDATE assignment_effects SET effectKind='live_mutation' WHERE assignmentId=?1",
        [
          ctx.assignment_id
        ]
      )

    captured = capture(ctx, "artifact-only operation and result")

    artifact_only =
      call
      |> put_in([:params, :artifact_id], captured.id)
      |> put_in([:params, :content_sha256], captured.hash)

    {artifact_only_id, log} =
      ExUnit.CaptureLog.with_log(fn ->
        assert %{attest: %{verdictKind: "verified", commitRefs: nil} = attest} =
                 result = file.(artifact_only)

        assert attest.artifactId == captured.id
        assert attest.contentSha256 == captured.hash
        refute Map.has_key?(result, :fyi)
        attest.id
      end)

    assert log =~ "verified_artifact_only assignmentId=#{ctx.assignment_id}"

    # Half a pair and a malformed digest still refuse.
    assert %{code: "operational_evidence_invalid"} =
             file.(put_in(artifact_only, [:params, :content_sha256], nil))

    assert %{code: "operational_evidence_invalid"} =
             file.(put_in(artifact_only, [:params, :content_sha256], "not-a-digest"))

    other_digest = String.duplicate("f", 64)

    digest_fyi = [
      "FYI: the captured bytes of artifact #{captured.id} have sha256 #{captured.hash}; " <>
        "this verdict cites #{other_digest}; decide for yourself whether that is acceptable"
    ]

    assert %{attest: %{id: digest_id, contentSha256: ^other_digest}, fyi: ^digest_fyi} =
             file.(put_in(artifact_only, [:params, :content_sha256], other_digest))

    {:ok, _} =
      DB.query(
        ctx.db,
        "INSERT INTO assignment_files(assignmentId,path) VALUES(?1,'notes/result.md')",
        [
          ctx.assignment_id
        ]
      )

    assert %{attest: %{id: files_id, artifactId: nil}, fyi: ^no_refs_fyi} = file.(call)

    assert Map.new(
             Tightbeam.Assignments.list_attests(ctx.db, ctx.assignment_id),
             &{&1.id, Map.get(&1, :fyi)}
           ) == %{
             empty_id => no_refs_fyi,
             empty_refs_id => no_refs_fyi,
             artifact_only_id => nil,
             digest_id => digest_fyi,
             files_id => no_refs_fyi
           }
  end

  test "verified filing binds captured evidence, inline metadata, and FYIs in one transaction",
       ctx do
    {:ok, _} =
      DB.query(
        ctx.db,
        "INSERT INTO assignment_effects(assignmentId,effectKind) VALUES(?1,'live_mutation')",
        [ctx.assignment_id]
      )

    captured = capture(ctx, "original operation and result")

    policy = %{
      name: "operation-evidence",
      archetypes: ["*"],
      purpose: "attest-operational-evidence",
      source: "test-policy",
      conditions: [
        %{fact: "assignment.effect_kind", op: "eq", value: "live_mutation"},
        %{fact: "assignment.declared_files_present", op: "eq", value: false}
      ]
    }

    snapshot =
      Rules.effective_snapshot()
      |> Map.put(:revision, "revision")
      |> Map.put(:policies, [policy])
      |> Map.put(:declarations, %{
        revision: "revision",
        names: %{
          "example/evidence" => %{
            name: "evidence",
            qualified: "example/evidence",
            records: ["attest"],
            many: false
          }
        }
      })

    call = %{
      verb: "attest",
      principal: {:session, ctx.holder},
      session_key: ctx.holder,
      origin: ctx.holder,
      rules_prechecked: true,
      params: %{
        assignment_id: ctx.assignment_id,
        kind: "verdict",
        verdict_kind: "verified",
        note: "Captured operation verified",
        artifact_id: captured.id,
        content_sha256: captured.hash,
        mementos: [{"example/evidence", ["receipt:one"]}]
      }
    }

    assert is_nil(call.params[:commit_refs])

    file = fn candidate ->
      Rules.with_snapshot(snapshot, fn -> ctx.handlers["attest"].(candidate) end)
    end

    # A refused filing writes neither the attest nor its inline metadata.
    malformed = put_in(call, [:params, :content_sha256], "not-a-digest")
    assert %{code: "operational_evidence_invalid"} = file.(malformed)
    assert {:ok, [[0]]} = DB.query(ctx.db, "SELECT count(*) FROM attests")
    assert {:ok, [[0]]} = DB.query(ctx.db, "SELECT count(*) FROM record_fyis")
    assert Mementos.current(ctx.db, "attest", "missing", "example/evidence") == []

    # A digest that differs from the captured bytes is filed with its metadata
    # and FYI in the same transaction.
    zeros = String.duplicate("0", 64)

    digest_fyi = [
      "FYI: the captured bytes of artifact #{captured.id} have sha256 #{captured.hash}; " <>
        "this verdict cites #{zeros}; decide for yourself whether that is acceptable"
    ]

    assert %{attest: %{contentSha256: ^zeros} = mismatched, fyi: ^digest_fyi} =
             file.(put_in(call, [:params, :content_sha256], zeros))

    assert Mementos.current(ctx.db, "attest", mismatched.id, "example/evidence") == [
             "receipt:one"
           ]

    assert %{attest: filed} = result = file.(call)
    refute Map.has_key?(result, :fyi)
    assert filed.artifactId == captured.id
    assert filed.contentSha256 == captured.hash
    assert filed.commitRefs == nil

    assert {:ok, [[artifact_id, digest]]} =
             DB.query(ctx.db, "SELECT artifactId, contentSha256 FROM attests WHERE id=?1", [
               filed.id
             ])

    assert {artifact_id, digest} == {captured.id, captured.hash}

    assert Map.new(
             Tightbeam.Assignments.list_attests(ctx.db, ctx.assignment_id),
             &{&1.id, {&1.artifactId, &1.contentSha256, Map.get(&1, :fyi)}}
           ) == %{
             mismatched.id => {artifact_id, zeros, digest_fyi},
             filed.id => {artifact_id, digest, nil}
           }

    assert Mementos.current(ctx.db, "attest", filed.id, "example/evidence") == ["receipt:one"]

    reviewer =
      Org.create(ctx.db, %{
        session_key: "agent:independent-reviewer",
        display_name: "Independent reviewer",
        owner_user_id: "owner",
        origin: "user:owner",
        spawned_by: Org.personal_session_key("owner"),
        archetype: "default",
        host: Placement.local_host_name(),
        harness: "codex",
        provider: "openai",
        model: Model.new("fable")
      })

    review_id = "asg_evidence_review"

    {:ok, _} =
      DB.query(
        ctx.db,
        "INSERT INTO assignments(id,subject,holderKey,openedBySession,openedAt,workItemId,reviewsAssignmentId) VALUES(?1,'Review captured operation',?2,?3,1,?4,?5)",
        [
          review_id,
          reviewer.session_key,
          Org.personal_session_key("owner"),
          ctx.item_id,
          ctx.assignment_id
        ]
      )

    review_call = %{
      call
      | principal: {:session, reviewer.session_key},
        session_key: reviewer.session_key,
        origin: reviewer.session_key,
        params: %{
          assignment_id: review_id,
          kind: "verdict",
          verdict_kind: "reviewed-clean",
          note: "Read the captured result only",
          artifact_id: captured.id,
          content_sha256: captured.hash
        }
    }

    # Startup can finish while its process remains under separately recorded
    # custody. Both holder and opener may report it before review arrives.
    completion_call =
      %{
        call
        | params: %{
            assignment_id: ctx.assignment_id,
            kind: "completion",
            note: "Startup observed; holder retains the foreground stop route"
          }
      }
      |> Map.put(:review_pending, true)

    assert %{assignment: %{state: "open"}, attest: holder_completion} = file.(completion_call)

    opener = Org.personal_session_key("owner")

    opener_call = %{
      completion_call
      | principal: {:session, opener},
        session_key: opener,
        origin: opener
    }

    assert %{assignment: %{state: "open"}, attest: opener_completion} = file.(opener_call)
    assert opener_completion.id != holder_completion.id

    reviewer_report =
      capture(
        %{ctx | assignment_id: review_id, holder: reviewer.session_key},
        "Independent clean review of the startup evidence"
      )

    wrong_subject = %{
      review_call
      | params: %{
          review_call.params
          | artifact_id: reviewer_report.id,
            content_sha256: reviewer_report.hash
        }
    }

    # Half a review pair still refuses and records nothing.
    assert %{code: "operational_evidence_invalid"} =
             file.(put_in(review_call, [:params, :content_sha256], nil))

    assert Tightbeam.Assignments.list_attests(ctx.db, review_id) == []

    assert {:ok, [["open", nil]]} =
             DB.query(ctx.db, "SELECT state,closingAttestId FROM assignments WHERE id=?1", [
               ctx.assignment_id
             ])

    producer_pair =
      "the producer's latest verified verdict cites artifact #{captured.id} sha256 #{captured.hash}"

    wrong_subject_fyi = [
      "FYI: this review cites artifact #{reviewer_report.id} sha256 #{reviewer_report.hash}; " <>
        producer_pair <> "; decide for yourself whether that is acceptable",
      "FYI: artifact #{reviewer_report.id} was produced by this review card, not by assignment " <>
        "#{ctx.assignment_id} that it reviews; decide for yourself whether that is acceptable"
    ]

    assert %{attest: wrong_subject_review, fyi: ^wrong_subject_fyi} = file.(wrong_subject)

    # The review is a recorded reviewed-clean conclusion; the pending holder
    # completion now closes the producer.
    assert {:ok, [["closed", closing_after_review]]} =
             DB.query(ctx.db, "SELECT state,closingAttestId FROM assignments WHERE id=?1", [
               ctx.assignment_id
             ])

    assert closing_after_review == holder_completion.id

    zeros_review = put_in(review_call, [:params, :content_sha256], zeros)

    wrong_review_fyi = [
      "FYI: this review cites artifact #{captured.id} sha256 #{zeros}; " <>
        producer_pair <> "; decide for yourself whether that is acceptable",
      "FYI: artifact #{captured.id} is recorded with sha256 #{captured.hash}; this verdict cites " <>
        "sha256 #{zeros}; decide for yourself whether that is acceptable"
    ]

    assert %{attest: wrong_review, fyi: ^wrong_review_fyi} = file.(zeros_review)

    assert %{attest: review} = review_result = file.(review_call)
    refute Map.has_key?(review_result, :fyi)
    assert {review.artifactId, review.contentSha256} == {captured.id, captured.hash}

    assert Map.new(
             Tightbeam.Assignments.list_attests(ctx.db, review_id),
             &{&1.id, Map.get(&1, :fyi)}
           ) == %{
             wrong_subject_review.id => wrong_subject_fyi,
             wrong_review.id => wrong_review_fyi,
             review.id => nil
           }

    assert {:ok, [["closed", "completed", closing_id, closer]]} =
             DB.query(
               ctx.db,
               "SELECT state,outcome,closingAttestId,closedBySession FROM assignments WHERE id=?1",
               [ctx.assignment_id]
             )

    assert closing_id == holder_completion.id
    assert closer == ctx.holder

    assert Enum.any?(
             Tightbeam.Assignments.list_attests(ctx.db, ctx.assignment_id),
             &(&1.id == opener_completion.id)
           )
  end

  test "create, assign, and dispatch attach declared metadata only on creation", ctx do
    :ok = Mementos.ensure_schema(ctx.db)

    snapshot =
      Rules.effective_snapshot()
      |> Map.put(:revision, "revision")
      |> Map.put(:declarations, %{
        revision: "revision",
        names: %{
          "example/label" => %{
            name: "label",
            qualified: "example/label",
            records: ["work_item", "assignment"],
            many: false
          }
        }
      })

    handlers = Gateway.handlers(%{db: ctx.db, wake_tick_ms: 1_000})
    execute = fn verb, call -> Rules.with_snapshot(snapshot, fn -> handlers[verb].(call) end) end

    item_call = %{
      principal: {:user, "owner"},
      origin: "user:owner",
      params: %{
        title: "Declared result",
        idempotency_key: "declared-result",
        mementos: [{"example/label", ["item-value"]}]
      }
    }

    item = execute.("work-item-create", item_call)
    assert Mementos.current(ctx.db, "work_item", item.id, "example/label") == ["item-value"]

    replay = put_in(item_call, [:params, :mementos], [{"example/label", ["different"]}])
    assert execute.("work-item-create", replay).id == item.id
    assert Mementos.current(ctx.db, "work_item", item.id, "example/label") == ["item-value"]

    common = %{
      principal: {:user, "owner"},
      origin: "user:owner",
      session_key: ctx.holder,
      target_role: nil,
      role_fallback: false
    }

    assign_call =
      Map.merge(common, %{
        params: %{
          subject: "Check recorded operation",
          work_item_id: item.id,
          idempotency_key: "declared-assignment",
          mementos: [{"example/label", ["assignment-value"]}]
        }
      })

    assignment = execute.("assign", assign_call)

    assert Mementos.current(ctx.db, "assignment", assignment.id, "example/label") == [
             "assignment-value"
           ]

    changed_assign = put_in(assign_call, [:params, :mementos], [{"example/label", ["new-value"]}])
    assert execute.("assign", changed_assign).id == assignment.id

    assert Mementos.current(ctx.db, "assignment", assignment.id, "example/label") == [
             "assignment-value"
           ]

    dispatched =
      execute.(
        "dispatch",
        Map.merge(common, %{
          params: %{
            subject: "Check dispatched operation",
            brief: "Inspect the recorded operation.",
            work_item_id: item.id,
            mementos: [{"example/label", ["dispatch-value"]}]
          }
        })
      )

    assert Mementos.current(ctx.db, "assignment", dispatched.id, "example/label") == [
             "dispatch-value"
           ]
  end

  defp capture(ctx, bytes) do
    params = %{
      kind: "report",
      title: "Captured evidence",
      origin_path: "/unavailable/evidence",
      work_item_id: ctx.item_id,
      produced_by_assignment_id: ctx.assignment_id
    }

    params =
      if is_binary(bytes),
        do: Map.put(params, :content_base64, Base.encode64(bytes)),
        else: params

    artifact =
      ctx.handlers["artifact-record"].(%{
        verb: "artifact-record",
        principal: {:session, ctx.holder},
        session_key: ctx.holder,
        origin: ctx.holder,
        params: params
      })

    refute Map.has_key?(artifact, :code)
    %{id: artifact.artifact_id, hash: artifact.content_sha256}
  end

  defp manifest(ctx, before, after_file, observation) do
    target = "device:/example/file"

    %{
      "schema" => "file-effect-evidence/v1",
      "assignmentId" => ctx.assignment_id,
      "target" => target,
      "before" => %{"target" => target, "artifactId" => before.id, "sha256" => before.hash},
      "after" => %{"target" => target, "artifactId" => after_file.id, "sha256" => after_file.hash},
      "observations" => [
        %{
          "scope" => "disk-bytes",
          "target" => target,
          "subject" => target,
          "resultIdentity" => after_file.hash,
          "artifactId" => observation.id,
          "sha256" => observation.hash
        }
      ]
    }
  end

  defp proof_call(ctx, manifest, pointer) do
    %{
      principal: {:session, ctx.holder},
      params: %{
        assignment_id: ctx.assignment_id,
        artifact_id: manifest.id,
        verdict_kind: "verified",
        content_sha256: manifest.hash
      },
      memento_writes: [{"example/evidence", [pointer]}]
    }
  end
end
