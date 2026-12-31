defmodule Tightbeam.ArtifactEvidence do
  @moduledoc false
  require Logger

  alias Tightbeam.{ArtifactArchive, ArtifactBlobStore, ArtifactContent, Artifacts}
  alias Tightbeam.WorkItemPlans.ArtifactReadings

  def prepare(db, call) do
    case {call.params[:verdict_kind], call.params[:artifact_id]} do
      {"verified", id} when is_binary(id) ->
        config = call[:artifact_evidence_config] || %{}
        primary = snapshot(db, id, config, ArtifactArchive.inline_limit(config))

        supporting =
          primary
          |> manifest_references()
          |> Map.new(fn id -> {id, snapshot(db, id, config, 0)} end)

        Map.put(call, :artifact_evidence, Map.put(supporting, id, primary))

      _ ->
        call
    end
  end

  # Compare the preflight with the current row under the write transaction.
  # Attest validation still owns attribution and the cited digest.
  def get(call, row) do
    case get_in(call, [:artifact_evidence, row.artifact_id]) do
      %{recorded: recorded, custody: custody} = snapshot
      when recorded == row.content_sha256 ->
        if custody == row[:custody] do
          case snapshot do
            %{tombstone: metadata} ->
              notice = Tightbeam.ArtifactBlobTombstone.notice(metadata)

              raise Tightbeam.Mementos.Refusal,
                code: notice.code,
                message: notice.message <> " (#{metadata["who"]}, #{metadata["when"]})"

            _ ->
              snapshot
          end
        end

      _ ->
        nil
    end
  end

  defp snapshot(db, id, config, limit) do
    if row = Artifacts.get(db, id) do
      ArtifactReadings.read(db, row, fn ->
        result = inspect_copy(db, id, row, config, limit)
        pinned = row[:custody] == "pinned"

        observed =
          case result do
            %{actual: sha} -> sha
            %{tombstone: _} -> :withdrawn
            nil when pinned -> :unavailable
            # The verifier never attempts an archive-home read.
            nil -> :skip
          end

        {result, if(pinned, do: "pinned_copy", else: "stored_content"), observed}
      end)
    end
  end

  defp inspect_copy(db, id, row, config, limit) do
    case row do
      %{custody: "pinned", content_sha256: digest} = row ->
        base =
          Tightbeam.BaseDir.configured()

        root = config[:artifact_blob_root] || ArtifactBlobStore.options(base)[:root]

        case ArtifactBlobStore.inspect_blob(
               root,
               digest,
               limit,
               Map.get(
                 config,
                 :artifact_blob_secondary_roots,
                 ArtifactBlobStore.secondary_roots()
               )
             ) do
          {:ok, blob} ->
            evidence(row, digest, blob.sha256, blob.bytes)

          {:error, {:tombstoned, metadata}} ->
            %{recorded: row.content_sha256, custody: row[:custody], tombstone: metadata}

          {:error, :archive_home_not_a_regular_file} ->
            Logger.warning(
              "Pinned artifact unavailable (archive_home_not_a_regular_file): blob is not a regular file"
            )

            nil

          {:error, reason} ->
            Logger.warning(
              "Pinned artifact read failed (#{reason}): #{:file.format_error(reason)}"
            )

            nil
        end

      row ->
        case ArtifactContent.fetch(db, id) do
          nil ->
            nil

          %{content: bytes, content_sha256: digest} ->
            actual = Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
            evidence(row, digest, actual, if(limit > 0, do: bytes))
        end
    end
  end

  defp evidence(row, digest, actual, bytes) do
    %{
      recorded: row.content_sha256,
      custody: row[:custody],
      digest: digest,
      actual: actual,
      bytes: bytes
    }
  end

  defp manifest_references(%{bytes: bytes, recorded: hash, actual: hash}) when is_binary(bytes) do
    case JSON.decode(bytes) do
      {:ok, %{"schema" => "file-effect-evidence/v1"} = manifest} ->
        observations = manifest["observations"]

        entries =
          [manifest["before"], manifest["after"]] ++
            if(is_list(observations), do: observations, else: [])

        Enum.flat_map(entries, fn
          %{"artifactId" => id} when is_binary(id) -> [id]
          _ -> []
        end)
        |> Enum.uniq()

      _ ->
        []
    end
  end

  defp manifest_references(_), do: []
end
