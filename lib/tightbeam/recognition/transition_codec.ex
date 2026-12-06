defmodule Tightbeam.Recognition.TransitionCodec do
  @moduledoc """
  Row-change transitions as plain JSON data.

  Transitions are the maps passed to `Tightbeam.DB.record_row_commit/2`. Their
  keys are atoms and their values are plain data. Encoding refuses anything
  that would not decode to the same term, so a commit fails loudly instead of
  storing a follow-up that replay would rebuild differently. Decoding turns keys
  back into existing atoms; a key this build does not know is an error, never a
  guess.
  """

  @spec encode!([map()]) :: [map()]
  def encode!(transitions) when is_list(transitions), do: Enum.map(transitions, &map!/1)

  @spec decode!([map()]) :: [map()]
  def decode!(transitions) when is_list(transitions), do: Enum.map(transitions, &decode_map!/1)

  @doc "Encode one atom-keyed map of plain data under the same rules."
  @spec encode_map!(map()) :: map()
  def encode_map!(map), do: map!(map)

  @doc "Decode one map written by `encode_map!/1`."
  @spec decode_map!(map()) :: map()
  def decode_map!(map) when is_map(map),
    do: Map.new(map, fn {key, value} -> {String.to_existing_atom(key), decode_value!(value)} end)

  defp map!(%_{} = struct),
    do: raise(ArgumentError, "transition holds a struct: #{inspect(struct.__struct__)}")

  defp map!(map) when is_map(map) do
    Map.new(map, fn
      {key, value} when is_atom(key) and key not in [nil, true, false] ->
        {Atom.to_string(key), value!(value)}

      {key, _value} ->
        raise ArgumentError, "transition key is not an atom: #{inspect(key)}"
    end)
  end

  defp map!(other), do: raise(ArgumentError, "transition is not a map: #{inspect(other)}")

  defp value!(value) when is_nil(value) or is_boolean(value) or is_number(value), do: value

  defp value!(value) when is_binary(value) do
    if String.valid?(value),
      do: value,
      else: raise(ArgumentError, "transition holds a non-UTF-8 binary")
  end

  defp value!(value) when is_list(value), do: Enum.map(value, &value!/1)
  defp value!(value) when is_map(value), do: map!(value)

  defp value!(value),
    do: raise(ArgumentError, "transition holds a value that is not plain data: #{inspect(value)}")

  defp decode_value!(value) when is_list(value), do: Enum.map(value, &decode_value!/1)
  defp decode_value!(value) when is_map(value), do: decode_map!(value)
  defp decode_value!(value), do: value
end
