defmodule Tightbeam.Capacity.ViewTest do
  use ExUnit.Case, async: true

  alias Tightbeam.Capacity.{Observation, View}

  @now 1_800_000_000_000
  @account %{
    "id" => "acct_fixture",
    "provider" => "anthropic",
    "label" => "Configured label",
    "loginState" => "signed_in",
    "identityKey" => "private-fixture"
  }

  test "usage and forecast remain separate and usage exposes the current serving state" do
    sample = %{
      plan: "max",
      observed_at: @now - 1_000,
      windows: [%{id: "five_hour", used_percent: 42}],
      diagnostics: [],
      subscription: %{status: "active", observed_at: @now},
      raw: %{"provider_account_id" => "sensitive-fixture"}
    }

    result = %{status: "cache", sample: sample, error: nil}

    assert %{sample: %{age_seconds: 1, serving: true, label: "Configured label"}} =
             usage = View.usage(@account, result, nil, true, @now)

    assert usage.summary.subscription_status == "active"
    refute inspect(usage) =~ "sensitive-fixture"
    refute inspect(usage) =~ "private-fixture"

    assert %{counts: %{"cache" => 1, "error" => 0, "stale" => 0, "live" => 0}} =
             View.aggregate_usage([usage], @now)

    assert %{status: "history_persistence_error"} =
             View.forecast(@account, %{Observation.empty() | sample: sample}, @now,
               history_error: "HISTORY_PERSISTENCE_ERROR"
             )

    stale_sample = %{
      sample
      | observed_at: @now - :timer.hours(1),
        subscription: %{observed_at: @now - :timer.hours(1), period_end_at: @now - 1}
    }

    stale_result = %{
      status: "stale",
      sample: stale_sample,
      error: %{code: "UPSTREAM_RATE_LIMITED"}
    }

    stale_usage = View.usage(@account, stale_result, nil, true, @now)
    assert stale_usage.summary.usage_freshness == "stale"
    assert stale_usage.summary.usage_age_seconds == 3600
    assert stale_usage.summary.subscription_status == "unknown"
    assert stale_usage.summary.subscription_status_reason == "period_end_passed"
  end
end
