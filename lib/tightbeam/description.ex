defmodule Tightbeam.Description do
  @moduledoc """
  Strict reading helpers shared by the checked-in descriptions in `priv/`:
  the wire command description (`Tightbeam.Wire.CommandContract`) and the state
  resource declaration (`Tightbeam.StateResourceContract`).

  Each description is JSON with a `version`, read at compile time by a reader that
  refuses and names anything it does not understand. These helpers return `:ok`,
  `{:ok, value}` or `{:error, message}`, where the message starts with the path
  of the offending field, so a reader can chain them in a `with`.
  """

  # Every name in a description becomes an atom or a CLI word; all readers cap it
  # the same way.
  @max_name_length 64

  @doc "Decode a description, or say that it is not JSON."
  @spec decode(String.t()) :: {:ok, term()} | {:error, String.t()}
  def decode(text) when is_binary(text) do
    case JSON.decode(text) do
      {:ok, document} -> {:ok, document}
      {:error, error} -> {:error, "not JSON: #{inspect(error)}"}
    end
  end

  @doc "Refuse any field of `map` not in `allowed`."
  def only_fields(map, allowed, path) do
    case Map.keys(map) -- allowed do
      [] -> :ok
      unknown -> {:error, "#{path}: unknown field(s) #{Enum.join(Enum.sort(unknown), ", ")}"}
    end
  end

  @doc "Refuse a `map` missing any field in `required`."
  def required_fields(map, required, path) do
    case Enum.reject(required, &Map.has_key?(map, &1)) do
      [] -> :ok
      missing -> {:error, "#{path}: missing field(s) #{Enum.join(missing, ", ")}"}
    end
  end

  @doc "Map a value through `allowed` (value => term), refusing anything else."
  def enum(value, allowed, path) do
    case Map.fetch(allowed, value) do
      {:ok, term} -> {:ok, term}
      :error -> {:error, "#{path}: #{inspect(value)} is not one of #{inspect(Map.keys(allowed))}"}
    end
  end

  @doc "A list of distinct strings."
  def strings(values, path) when is_list(values) do
    if Enum.all?(values, &is_binary/1),
      do: with(:ok <- unique(values, path), do: {:ok, values}),
      else: {:error, "#{path}: expected a list of strings"}
  end

  def strings(_values, path), do: {:error, "#{path}: expected a list of strings"}

  @doc "Refuse a list with a repeated value."
  def unique(values, path) do
    if Enum.uniq(values) == values,
      do: :ok,
      else: {:error, "#{path}: repeated value"}
  end

  @doc "An optional field: `{:ok, nil}` when absent, else the value if `valid?` accepts it."
  def optional(spec, field, valid?, expected, path) do
    case Map.fetch(spec, field) do
      :error ->
        {:ok, nil}

      {:ok, value} ->
        if valid?.(value),
          do: {:ok, value},
          else: {:error, "#{path}.#{field}: expected #{expected}"}
    end
  end

  @doc "A string no longer than the shared name cap."
  def short_name?(name), do: is_binary(name) and byte_size(name) <= @max_name_length

  @doc "The shared name cap, in bytes."
  def max_name_length, do: @max_name_length
end
