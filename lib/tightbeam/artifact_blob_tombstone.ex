defmodule Tightbeam.ArtifactBlobTombstone do
  @moduledoc false
  @magic "TIGHTBEAM-ARTIFACT-BLOB-TOMBSTONE-V1\n"

  # Matching content is always a real blob, even if it looks exactly like a marker.
  # The store invokes this parser only after a digest mismatch on the same file.
  def probe(file, expected) do
    case :file.read(file, byte_size(@magic)) do
      {:ok, @magic} ->
        with {:ok, json} <- read_metadata(file, []),
             {:ok,
              %{"who" => who, "when" => at, "why" => why, "sha256" => ^expected, "size" => size} =
                value} <- JSON.decode(json),
             true <-
               map_size(value) == 5 and is_binary(who) and is_integer(at) and
                 is_binary(why) and is_integer(size) and size >= 0 do
          {:error, {:tombstoned, value}}
        else
          _ -> :content
        end

      {:error, _} = error ->
        error

      _ ->
        :content
    end
  end

  defp read_metadata(file, chunks) do
    case :file.read(file, 64 * 1024) do
      {:ok, bytes} -> read_metadata(file, [bytes | chunks])
      :eof -> {:ok, chunks |> Enum.reverse() |> IO.iodata_to_binary()}
      error -> error
    end
  end

  def notice(value) do
    %{code: "artifact_tombstoned", message: "tombstoned: #{value["why"]}", tombstone: value}
  end

  def write(path, metadata) do
    temporary =
      path <> ".tombstone-" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)

    try do
      case File.open(temporary, [:write, :binary, :raw, :exclusive], fn file ->
             with :ok <- File.chmod(temporary, 0o600),
                  :ok <- :file.write(file, [@magic, JSON.encode!(metadata), "\n"]),
                  :ok <- :file.sync(file),
                  do: File.rename(temporary, path)
           end) do
        {:ok, result} -> result
        error -> error
      end
    after
      File.rm(temporary)
    end
  end
end
