defmodule Tightbeam.ArtifactBlobTombstone do
  @moduledoc false
  @magic "TIGHTBEAM-ARTIFACT-BLOB-TOMBSTONE-V1\n"

  def probe(file) do
    case :file.read(file, byte_size(@magic)) do
      {:ok, @magic} ->
        case JSON.decode(read_metadata(file, [])) do
          {:ok,
           %{"who" => who, "when" => at, "why" => why, "sha256" => sha, "size" => size} = value}
          when is_binary(who) and is_integer(at) and is_binary(why) and is_binary(sha) and
                 is_integer(size) ->
            {:error, {:tombstoned, value}}

          _ ->
            {:error, :invalid_blob_tombstone}
        end

      {:error, _} = error ->
        error

      _ ->
        {:ok, 0} = :file.position(file, :bof)
        :content
    end
  end

  defp read_metadata(file, chunks) do
    case :file.read(file, 64 * 1024) do
      {:ok, bytes} -> read_metadata(file, [bytes | chunks])
      :eof -> chunks |> Enum.reverse() |> IO.iodata_to_binary()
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
