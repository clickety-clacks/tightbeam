defmodule Tightbeam.Wire.UnknownParams do
  @moduledoc """
  Parameters a dispatch caller sent that the verb does not know.

  The router keeps unknown parameters for every existing verb, as it always has,
  and reports them here: a per-verb counter and a log line naming the verb, the
  key names (capped in length and number, never their values), the credential
  kind and whether the caller identified itself as the CLI. A verb whose
  description is strict refuses them instead.

  The counter is read with `counts/0` (for example over a release remote
  console). Log lines are bounded: one when a verb's count reaches 1, 10, 100
  and so on, and one the first time a verb sees a given set of key names, up
  to a fixed number of remembered sets.
  """

  require Logger

  @table __MODULE__
  @max_key_length 64
  @max_keys 8
  @max_remembered_key_sets 512

  @doc "Create the counter table. Called once at application start."
  def init do
    :ets.new(@table, [:named_table, :public, :set])
    :ets.insert(@table, {:key_sets, 0})
    :ok
  end

  @doc false
  # Clears the counts and remembered key sets, keeping the table and its owner.
  def reset do
    :ets.delete_all_objects(@table)
    :ets.insert(@table, {:key_sets, 0})
    :ok
  end

  @doc """
  The sent parameter names the verb does not know, sorted. `known` is the
  router's per-verb map, keyed by underscored name.
  """
  @spec unknown(map(), %{String.t() => atom()}) :: [String.t()]
  def unknown(params, known) when is_map(params) do
    params
    |> Map.keys()
    |> Enum.reject(&(is_binary(&1) and Map.has_key?(known, Macro.underscore(&1))))
    |> Enum.map(&to_string/1)
    |> Enum.sort()
  end

  @doc """
  What the router does with them: nothing, report, or (for a strict verb)
  refuse with a message naming the keys.
  """
  @spec verdict(String.t(), [String.t()], boolean()) ::
          :ok | :report | {:refuse, String.t()}
  def verdict(_verb, [], _strict), do: :ok
  def verdict(verb, keys, true), do: {:refuse, "#{verb} does not take: #{describe(keys)}"}
  def verdict(_verb, _keys, false), do: :report

  @doc "Count and, when due, log one report."
  @spec record(String.t(), [String.t()], String.t(), String.t()) :: :ok
  def record(verb, keys, credential, client) do
    count = :ets.update_counter(@table, {:verb, verb}, 1, {{:verb, verb}, 0})

    # Remember the key set even when the count alone is due, so it is not logged twice.
    new_key_set? = new_key_set?(verb, keys)

    if power_of_ten?(count) or new_key_set? do
      Logger.warning(
        "unknown dispatch params verb=#{verb} keys=#{describe(keys)} " <>
          "credential=#{credential} client=#{client} count=#{count}"
      )
    end

    :ok
  end

  @doc "Reports so far, by verb."
  @spec counts() :: %{String.t() => pos_integer()}
  def counts do
    for {{:verb, verb}, count} <- :ets.tab2list(@table), into: %{}, do: {verb, count}
  end

  @doc "Key names for a log line or refusal: each capped, and at most a few."
  @spec describe([String.t()]) :: String.t()
  def describe(keys) do
    shown =
      keys
      |> Enum.take(@max_keys)
      |> Enum.map_join(",", fn key ->
        key =
          if String.length(key) > @max_key_length,
            do: String.slice(key, 0, @max_key_length) <> "…",
            else: key

        inspect(key)
      end)

    case length(keys) - @max_keys do
      more when more > 0 -> "#{shown} (+#{more} more)"
      _ -> shown
    end
  end

  defp power_of_ten?(1), do: true
  defp power_of_ten?(count) when rem(count, 10) == 0, do: power_of_ten?(div(count, 10))
  defp power_of_ten?(_count), do: false

  defp new_key_set?(verb, keys) do
    key_set = {:key_set, verb, describe(keys)}

    cond do
      :ets.member(@table, key_set) ->
        false

      :ets.update_counter(@table, :key_sets, 1) > @max_remembered_key_sets ->
        false

      true ->
        :ets.insert_new(@table, {key_set})
    end
  end
end
