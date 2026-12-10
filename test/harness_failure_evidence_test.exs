defmodule Tightbeam.HarnessFailureEvidenceTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.Harness
  alias Tightbeam.Harness.FailureEvidence

  @at DateTime.to_unix(~U[2025-08-14 23:00:00Z], :millisecond)
  @reset DateTime.to_unix(~U[2025-08-15 00:00:00Z], :millisecond)
  @claude %{
    "data" => %{"errorKind" => "rate_limit"},
    "message" => "You've hit your weekly limit · resets Aug 15, 12am (UTC)"
  }
  @codex Path.expand("fixtures/harness_recovery/main-wake-c1-codex.json", __DIR__)
         |> File.read!()
         |> JSON.decode!()
         |> Map.fetch!("reason")

  test "evidence retains its inspection fallback and logs unexpected encoding failures safely" do
    malformed = %{[:private_evidence_key] => "private-evidence-value"}

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert FailureEvidence.evidence_text(malformed) ==
                 inspect(malformed, limit: 50, printable_limit: 4_000)
      end)

    assert log =~ "Harness failure evidence JSON encoding failed: error ArgumentError"
    refute log =~ "private_evidence_key"
    refute log =~ "private-evidence-value"

    native = {:task_crash, "fixture reason"}

    quiet_log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert FailureEvidence.evidence_text(native) == inspect(native)
      end)

    refute quiet_log =~ "Harness failure evidence JSON encoding failed"
  end

  test "captured Codex quota is authoritative only on its registered adapter" do
    for origin <- [:turn, :compactor] do
      assert %{class: "rate-limit-dead", authoritative?: true, scope: :account, reset_at: nil} =
               assess(:codex, @codex, origin)

      assert %{class: "rate-limit-dead", authoritative?: false, reset_at: nil} =
               assess(:claude, @codex, origin)
    end
  end

  test "Claude ordinary, compactor and legacy reset evidence stay distinct" do
    assert %{authoritative?: false, scope: :account, reset_at: @reset} =
             assess(:claude, @claude, :turn)

    assert %{authoritative?: true, scope: :account, reset_at: nil} =
             assess(:claude, {:prompt_failed, @claude}, :compactor)

    explicit = put_in(@claude["message"], "You've hit your Sonnet weekly limit · resets 12am UTC")

    assert %{scope: {:model, "claude-sonnet-5"}, reset_at: @reset} =
             assess(:claude, explicit, :turn)

    assert %{scope: {:model, %Tightbeam.Model{family: "claude-sonnet-5"}}, authoritative?: false} =
             assess(:claude, explicit, :compactor)

    unknown = put_in(@claude["message"], "You've hit your weekly limit · resets 12am local time")
    assert %{scope: :account, reset_at: nil} = assess(:claude, unknown, :turn)

    cause = "stage=prompt reason=" <> JSON.encode!(@claude)
    assert Harness.legacy_reset_deadline("claude", cause, @at) == @reset
    assert Harness.legacy_reset_deadline("codex", cause, @at) == @reset
    assert Harness.legacy_reset_deadline("codex", "stage=prompt reason={", @at) == nil

    for evidence <- [
          Map.delete(@claude, "data"),
          put_in(@claude["message"], "You've hit your weekly limit · resets 12am (No/Such_Zone)")
        ] do
      assert Harness.legacy_reset_deadline("codex", JSON.encode!(evidence), @at) == nil
    end

    assert Harness.legacy_reset_deadline("claude", "legacy prose", @at) == nil
  end

  test "Pi's existing flag gates adapter retry and health replay separately from wake reporting" do
    prior = Application.fetch_env(:tightbeam, :pi_typed_turn_failures_enabled)

    on_exit(fn ->
      case prior do
        {:ok, value} -> Application.put_env(:tightbeam, :pi_typed_turn_failures_enabled, value)
        :error -> Application.delete_env(:tightbeam, :pi_typed_turn_failures_enabled)
      end
    end)

    reason = %{
      "message" => "Provider rate limit",
      "data" => %{"errorKind" => "pi_retry_exhausted"}
    }

    Application.put_env(:tightbeam, :pi_typed_turn_failures_enabled, false)
    assert %{adapter_retry?: false, replay_class: "rate-limit-dead"} = assess(:pi, reason, :turn)

    Application.put_env(:tightbeam, :pi_typed_turn_failures_enabled, true)
    assert %{adapter_retry?: true, replay_class: nil} = assess(:pi, reason, :turn)

    assert %{adapter_retry?: false, replay_class: "rate-limit-dead"} =
             assess(:claude, reason, :turn)
  end

  test "Antigravity quota evidence is authoritative with relative reset durations" do
    for {duration, expected_ms} <- [
          {"27m52s", (27 * 60 + 52) * 1_000},
          {"1h2m3s", (3_600 + 2 * 60 + 3) * 1_000},
          {"45s", 45_000},
          {"2h", 7_200_000},
          {"1d2h3m", (86_400 + 2 * 3_600 + 3 * 60) * 1_000}
        ] do
      typed = %{
        "code" => -32_000,
        "message" =>
          "⚠ Individual quota reached. Please upgrade your subscription to increase your limits. Resets in #{duration}.",
        "data" => %{"errorKind" => "rate_limit", "reason" => "RESOURCE_EXHAUSTED"}
      }

      expected = @at + expected_ms

      assert %{
               class: "rate-limit-dead",
               authoritative?: true,
               account_quota?: true,
               scope: :account,
               reset_at: ^expected,
               replay_class: "rate-limit-dead"
             } = assess(:antigravity, typed, :turn)
    end

    raw_rpc = %{
      "code" => -32_000,
      "message" => "RESOURCE_EXHAUSTED: Individual quota reached. Resets in 45s."
    }

    expected_rpc = @at + 45_000

    assert %{
             class: "rate-limit-dead",
             authoritative?: true,
             account_quota?: true,
             scope: :account,
             reset_at: ^expected_rpc
           } = assess(:antigravity, raw_rpc, :turn)

    expected_text = @at + (27 * 60 + 52) * 1_000

    assert %{
             class: "rate-limit-dead",
             authoritative?: true,
             account_quota?: true,
             scope: :account,
             reset_at: ^expected_text
           } =
             assess(
               :antigravity,
               "Individual quota reached. Resets in 27m52s.",
               :turn
             )

    atom_map = %{
      code: -32_000,
      message: "Individual quota reached. Resets in 2h.",
      data: %{reason: "RESOURCE_EXHAUSTED"}
    }

    expected_atom = @at + 7_200_000

    assert %{
             class: "rate-limit-dead",
             authoritative?: true,
             account_quota?: true,
             scope: :account,
             reset_at: ^expected_atom
           } = assess(:antigravity, atom_map, :turn)

    for malformed <- [
          "Individual quota reached. Resets in 27m52sec.",
          "Individual quota reached. Resets in 1h2x.",
          "Individual quota reached. Resets in 27m52.",
          "Individual quota reached. Resets in 27m 52sec.",
          "Individual quota reached. Resets in 27m 52.",
          "Individual quota reached. Resets in\n27m52s.",
          "Individual quota reached. Resets in 0s."
        ] do
      assert %{
               class: "rate-limit-dead",
               authoritative?: true,
               account_quota?: true,
               reset_at: nil
             } = assess(:antigravity, malformed, :turn)
    end

    assert FailureEvidence.classify_turn_failure("Individual quota reached. Resets in 27m52s.") ==
             "rate-limit-dead"

    assert FailureEvidence.scope("Individual quota reached.", "gemini-test") == :account
    assert FailureEvidence.scope("Rate limited, resets in 27m52s.", "gemini-test") == :account

    assert FailureEvidence.scope("Rate limited, resets in 27m52sec.", "gemini-test") ==
             {:model, "gemini-test"}

    assert FailureEvidence.scope("Rate limited, resets in\n27m52s.", "gemini-test") ==
             {:model, "gemini-test"}
  end

  defp assess(harness, reason, origin) do
    Harness.assess_failure(harness, reason, %{
      origin: origin,
      stage: :prompt,
      observed_at: @at,
      model: "claude-sonnet-5"
    })
  end
end
