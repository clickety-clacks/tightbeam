defmodule Tightbeam.ArtifactBlobPath do
  @moduledoc false

  def resolve(path, roots) do
    case File.lstat(path) do
      {:ok, %{type: :symlink}} when roots != [] -> secondary_target(path, roots)
      {:ok, %{type: :symlink}} -> {:error, :archive_home_not_a_regular_file}
      {:ok, _} -> {:ok, path}
      error -> error
    end
  end

  def secondary_target(path, roots) do
    with {:ok, target} <- realpath(path),
         {:ok, %{type: :regular}} <- File.stat(target),
         true <- Enum.any?(roots, &inside?(target, &1)) do
      {:ok, target}
    else
      {:error, :enoent} -> {:error, :artifact_blob_symlink_dangling}
      {:error, _} = error -> error
      _ -> {:error, :archive_home_not_a_regular_file}
    end
  end

  defp inside?(target, root) do
    case realpath(root) do
      {:ok, canonical} -> String.starts_with?(target, String.trim_trailing(canonical, "/") <> "/")
      _ -> false
    end
  end

  defp realpath(path) do
    case System.cmd("/bin/realpath", [path], stderr_to_stdout: true) do
      {resolved, 0} ->
        {:ok, String.trim_trailing(resolved, "\n")}

      _ ->
        case File.stat(path) do
          {:error, _} = error -> error
          _ -> {:error, :artifact_blob_symlink_unresolved}
        end
    end
  end
end
