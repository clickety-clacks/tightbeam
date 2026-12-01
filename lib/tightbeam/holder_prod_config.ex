defmodule Tightbeam.HolderProdConfig do
  @moduledoc false

  alias Tightbeam.DB.Txn

  @settings %{
    "holder-prod-hourly-cap" => {:holder_prod_hourly_cap, 16},
    "holder-prod-mode" => {:holder_prod_mode, "sending"},
    "holder-prod-quiet-minutes" => {:holder_prod_quiet_minutes, 30}
  }
  @modes ~w(sending report-only off)
  @max_quiet_minutes 525_600

  defguard is_setting(key) when is_map_key(@settings, key)

  def effective(%Txn{} = txn) do
    stored =
      txn
      |> Txn.q("""
      SELECT key, value FROM org_settings
      WHERE key IN ('holder-prod-hourly-cap', 'holder-prod-mode', 'holder-prod-quiet-minutes')
      """)
      |> Map.new(fn [key, value] -> {key, value} end)

    Map.new(@settings, fn {key, {env_key, default}} ->
      {value, source} =
        case Map.fetch(stored, key) do
          {:ok, value} -> {decode(key, value), "persisted"}
          :error -> boot_default(env_key, default)
        end

      {key, %{value: value, source: source}}
    end)
  end

  def scheduler_settings(txn) do
    %{
      "holder-prod-hourly-cap" => %{value: cap},
      "holder-prod-mode" => %{value: mode},
      "holder-prod-quiet-minutes" => %{value: quiet_minutes}
    } = effective(txn)

    %{cap: cap, mode: mode, quiet_minutes: quiet_minutes}
  end

  def validate("holder-prod-mode", value) when value in @modes, do: :ok

  def validate("holder-prod-hourly-cap", value) when is_integer(value) and value > 0,
    do: :ok

  def validate("holder-prod-quiet-minutes", value)
      when is_integer(value) and value in 1..@max_quiet_minutes,
      do: :ok

  def validate(key, _value) do
    requirement =
      case key do
        "holder-prod-mode" -> "sending, report-only, or off"
        "holder-prod-hourly-cap" -> "a positive integer"
        "holder-prod-quiet-minutes" -> "an integer from 1 through #{@max_quiet_minutes}"
      end

    {:error, "#{key} must be #{requirement}"}
  end

  defp decode("holder-prod-mode", value) when value in @modes, do: value
  defp decode("holder-prod-mode", value),
    do: raise(ArgumentError, "invalid stored HolderProd mode: #{inspect(value)}")

  defp decode(_key, value), do: String.to_integer(value)

  defp boot_default(:holder_prod_mode, default) do
    case Application.fetch_env(:tightbeam, :holder_prod_mode) do
      {:ok, mode} -> {mode, "environment"}
      :error -> legacy_mode(default)
    end
  end

  defp boot_default(env_key, default) do
    case Application.fetch_env(:tightbeam, env_key) do
      {:ok, value} -> {value, "environment"}
      :error -> {default, "default"}
    end
  end

  defp legacy_mode(default) do
    case Application.fetch_env(:tightbeam, :holder_prod_report_only) do
      {:ok, true} -> {"report-only", "environment"}
      {:ok, false} -> {"sending", "environment"}
      :error -> {default, "default"}
    end
  end
end
