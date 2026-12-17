defmodule Tightbeam.Harness.Antigravity.Usage do
  @moduledoc false

  # Normalizes `agy usage --json` into the capacity sample every harness reports.
  # The CLI groups quota buckets by the models they cover; each bucket carries a
  # window name, the fraction still remaining and when it resets. A group is the
  # window's model scope, and the remaining fraction becomes percent used.

  @window_unit_seconds %{"s" => 1, "m" => 60, "h" => 3_600, "d" => 86_400, "w" => 604_800}
  @named_window_seconds %{"daily" => 86_400, "weekly" => 604_800}

  @doc """
  Decode the helper's report of one `agy usage --json` run.

  `report` is `%{"exit" => status, "output" => stdout}` or `%{"timeout" => true}`.
  """
  def decode(%{"timeout" => true}, _observed_at), do: {:error, %{code: "UPSTREAM_TIMEOUT"}}

  def decode(%{"exit" => status, "output" => output}, observed_at)
      when is_integer(status) and is_binary(output) do
    case JSON.decode(output) do
      {:ok, %{"status" => "SUCCESS", "command" => %{"data" => %{"groups" => groups}}}}
      when is_list(groups) ->
        sample(groups, observed_at)

      {:ok, _other} ->
        contract_changed()

      {:error, _} when status != 0 ->
        if output =~ ~r/sign in/i,
          do: {:error, %{code: "CREDENTIAL_MISSING"}},
          else: {:error, %{code: "UPSTREAM_UNAVAILABLE"}}

      {:error, _} ->
        contract_changed()
    end
  end

  def decode(_report, _observed_at), do: contract_changed()

  defp sample(groups, observed_at) do
    with {:ok, windows} <- windows(groups),
         [_ | _] <- windows,
         true <- unique_ids?(windows) do
      {:ok,
       %{
         observed_at: observed_at,
         plan: nil,
         windows: windows,
         diagnostics: [],
         subscription: %{}
       }}
    else
      _ -> contract_changed()
    end
  end

  defp windows(groups) do
    groups
    |> Enum.reduce_while({:ok, []}, fn group, {:ok, acc} ->
      case group_windows(group) do
        {:ok, windows} -> {:cont, {:ok, acc ++ windows}}
        :error -> {:halt, :error}
      end
    end)
  end

  defp group_windows(%{"name" => name, "buckets" => buckets})
       when is_binary(name) and name != "" and is_list(buckets) do
    Enum.reduce_while(buckets, {:ok, []}, fn bucket, {:ok, acc} ->
      case window(name, bucket) do
        {:ok, window} -> {:cont, {:ok, acc ++ [window]}}
        :error -> {:halt, :error}
      end
    end)
  end

  defp group_windows(_group), do: :error

  defp window(
         group,
         %{"id" => id, "window" => label, "remaining_fraction" => remaining} = bucket
       )
       when is_binary(id) and id != "" and is_binary(label) and is_number(remaining) and
              remaining >= 0 and remaining <= 1 do
    with {:ok, resets_at} <- reset_at(bucket["reset_time"]) do
      {:ok,
       %{
         id: id,
         name: "#{group} #{label}",
         used_percent: Float.round((1 - remaining) * 100, 4),
         resets_at: resets_at,
         reset_after_seconds: nil,
         window_seconds: window_seconds(label),
         scope: "model",
         model: group
       }}
    end
  end

  defp window(_group, _bucket), do: :error

  defp reset_at(nil), do: {:ok, nil}

  defp reset_at(time) when is_binary(time) do
    case DateTime.from_iso8601(time) do
      {:ok, datetime, _offset} -> {:ok, DateTime.to_unix(datetime, :millisecond)}
      {:error, _} -> :error
    end
  end

  defp reset_at(_time), do: :error

  defp window_seconds(label) do
    case Map.fetch(@named_window_seconds, label) do
      {:ok, seconds} ->
        seconds

      :error ->
        case Regex.run(~r/\A(\d+)([smhdw])\z/, label) do
          [_, amount, unit] when amount != "0" ->
            String.to_integer(amount) * Map.fetch!(@window_unit_seconds, unit)

          _ ->
            nil
        end
    end
  end

  defp unique_ids?(windows), do: length(windows) == windows |> Enum.uniq_by(& &1.id) |> length()

  defp contract_changed, do: {:error, %{code: "UPSTREAM_CONTRACT_CHANGED"}}
end
