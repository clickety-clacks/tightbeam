defmodule Tightbeam.Harness.Antigravity.Usage do
  @moduledoc false

  # Normalizes `agy usage --json` into the capacity sample every harness reports.
  # The CLI groups quota buckets by the models they cover; each bucket carries a
  # window name, the fraction still remaining and when it resets. A group is the
  # window's model scope, and the remaining fraction becomes percent used.
  #
  # A bucket or group that does not decode, or repeats a bucket id already read,
  # is left out and reported in the sample's diagnostics; the windows that do
  # decode are kept. Only a reading with the wrong top-level shape, or one in
  # which no window decodes, is a changed contract.

  @window_unit_seconds %{"s" => 1, "m" => 60, "h" => 3_600, "d" => 86_400, "w" => 604_800}
  @named_window_seconds %{"daily" => 86_400, "weekly" => 604_800}
  @omitted %{
    code: "ANTIGRAVITY_USAGE_WINDOW_OMITTED",
    message: "Antigravity omitted an invalid, duplicate or unrecognized usage window."
  }

  @doc """
  Decode the helper's report of one `agy usage --json` run.

  `report` is `%{"exit" => status, "output" => stdout, "error" => stderr}` or
  `%{"timeout" => true}`. A signed-out profile exits non-zero with its sign-in
  message on stderr and nothing on stdout, so both streams are classified.
  """
  def decode(%{"timeout" => true}, _observed_at), do: {:error, %{code: "UPSTREAM_TIMEOUT"}}

  def decode(%{"exit" => status, "output" => output, "error" => error}, observed_at)
      when is_integer(status) and is_binary(output) and is_binary(error) do
    case JSON.decode(output) do
      {:ok, %{"status" => "SUCCESS", "command" => %{"data" => %{"groups" => groups}}}}
      when is_list(groups) ->
        sample(groups, observed_at)

      {:ok, _other} ->
        contract_changed()

      {:error, _} when status != 0 ->
        if output =~ ~r/sign in/i or error =~ ~r/sign in/i,
          do: {:error, %{code: "CREDENTIAL_MISSING"}},
          else: {:error, %{code: "UPSTREAM_UNAVAILABLE"}}

      {:error, _} ->
        contract_changed()
    end
  end

  def decode(_report, _observed_at), do: contract_changed()

  defp sample(groups, observed_at) do
    {windows, omitted} =
      Enum.reduce(groups, {[], 0}, fn group, {windows, omitted} ->
        case group_buckets(group) do
          {:ok, name, buckets} ->
            Enum.reduce(buckets, {windows, omitted}, fn bucket, {windows, omitted} ->
              case window(name, bucket) do
                {:ok, window} ->
                  if Enum.any?(windows, &(&1.id == window.id)),
                    do: {windows, omitted + 1},
                    else: {[window | windows], omitted}

                :error ->
                  {windows, omitted + 1}
              end
            end)

          :error ->
            {windows, omitted + 1}
        end
      end)

    case Enum.reverse(windows) do
      [] ->
        contract_changed()

      windows ->
        {:ok,
         %{
           observed_at: observed_at,
           plan: nil,
           windows: windows,
           diagnostics: List.duplicate(@omitted, omitted),
           subscription: %{}
         }}
    end
  end

  defp group_buckets(%{"name" => name, "buckets" => buckets})
       when is_binary(name) and name != "" and is_list(buckets),
       do: {:ok, name, buckets}

  defp group_buckets(_group), do: :error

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
         # The CLI writes a whole fraction as an integer (0 or 1).
         used_percent: Float.round((1 - remaining) * 100.0, 4),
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

  defp contract_changed, do: {:error, %{code: "UPSTREAM_CONTRACT_CHANGED"}}
end
