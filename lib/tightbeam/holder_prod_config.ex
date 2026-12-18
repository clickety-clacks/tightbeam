defmodule Tightbeam.HolderProdConfig do
  @moduledoc false

  alias Tightbeam.DB.Txn

  @settings %{
    "holder-prod-hourly-cap" => :holder_prod_hourly_cap,
    "holder-prod-mode" => :holder_prod_mode,
    "holder-prod-quiet-minutes" => :holder_prod_quiet_minutes,
    "holder-prod-scan-interval-seconds" => :holder_prod_scan_interval_seconds,
    "holder-prod-per-scan-cap" => :holder_prod_per_scan_cap
  }
  @modes ~w(sending report-only off)
  @max_quiet_minutes 525_600

  defguard is_setting(key) when is_map_key(@settings, key)

  def effective(%Txn{} = txn) do
    stored =
      txn
      |> Txn.q("""
      SELECT key, value FROM org_settings
      WHERE key IN ('holder-prod-hourly-cap', 'holder-prod-mode', 'holder-prod-quiet-minutes',
                    'holder-prod-scan-interval-seconds', 'holder-prod-per-scan-cap')
      """)
      |> Map.new(fn [key, value] -> {key, value} end)

    Map.new(@settings, fn {key, env_key} ->
      {value, source} =
        case Map.fetch(stored, key) do
          {:ok, value} -> {decode(key, value), "persisted"}
          :error -> boot_default(env_key)
        end

      {key, %{value: value, source: source}}
    end)
  end

  def scheduler_settings(txn) do
    %{
      "holder-prod-hourly-cap" => %{value: cap},
      "holder-prod-mode" => %{value: mode},
      "holder-prod-quiet-minutes" => %{value: quiet_minutes},
      "holder-prod-scan-interval-seconds" => %{value: scan_interval_seconds},
      "holder-prod-per-scan-cap" => %{value: per_scan_cap}
    } = effective(txn)

    %{
      cap: cap,
      mode: mode,
      quiet_minutes: quiet_minutes,
      scan_interval_seconds: scan_interval_seconds,
      per_scan_cap: per_scan_cap
    }
  end

  def validate("holder-prod-mode", value) when value in @modes, do: :ok

  @positive_settings ~w(holder-prod-hourly-cap holder-prod-scan-interval-seconds holder-prod-per-scan-cap)
  def validate(key, value) when key in @positive_settings and is_integer(value) and value > 0,
    do: :ok

  def validate("holder-prod-quiet-minutes", value)
      when is_integer(value) and value in 1..@max_quiet_minutes,
      do: :ok

  def validate(key, _value) do
    requirement =
      case key do
        "holder-prod-mode" -> "sending, report-only, or off"
        key when key in @positive_settings -> "a positive integer"
        "holder-prod-quiet-minutes" -> "an integer from 1 through #{@max_quiet_minutes}"
      end

    {:error, "#{key} must be #{requirement}"}
  end

  defp decode("holder-prod-mode", value) when value in @modes, do: value

  defp decode("holder-prod-mode", value),
    do: raise(ArgumentError, "invalid stored HolderProd mode: #{inspect(value)}")

  defp decode(_key, value), do: String.to_integer(value)

  defp boot_default(:holder_prod_mode) do
    case Tightbeam.FeatureFlags.fetch(:holder_prod_mode) do
      {:ok, mode} -> {mode, "environment"}
      :error -> legacy_mode()
    end
  end

  defp boot_default(env_key) do
    case Tightbeam.FeatureFlags.fetch(env_key) do
      {:ok, value} -> {value, "environment"}
      :error -> {Tightbeam.FeatureFlags.default(env_key), "default"}
    end
  end

  defp legacy_mode() do
    case Tightbeam.FeatureFlags.fetch(:holder_prod_report_only) do
      {:ok, true} -> {"report-only", "environment"}
      _ -> {Tightbeam.FeatureFlags.default(:holder_prod_mode), "default"}
    end
  end
end
