defmodule Tightbeam.Harness.Antigravity.Target do
  @moduledoc false

  alias Tightbeam.Harness.{Antigravity, Support}

  @external_resource Path.expand("../../../../priv/antigravity/target_runtime.py", __DIR__)
  @script File.read!(@external_resource)

  def launch(destination, request) do
    ["ssh" | Support.ssh_opts()] ++ [destination, "exec" | command("launch", request)]
  end

  def run(destination, action, request, run \\ &Support.system_cmd_out/1) do
    argv = ["ssh" | Support.ssh_opts()] ++ [destination, "exec" | command(action, request)]

    with {:ok, {output, 0}} <- Support.bounded_run(run, argv, 8_000),
         {:ok, result} when is_map(result) <- JSON.decode(output) do
      {:ok, result}
    else
      _ -> {:error, :unverified_antigravity_target}
    end
  end

  def identity(destination, home, action, cwd, digest, guidance \\ nil) do
    request = %{
      home: home,
      cwd: cwd,
      digest: digest,
      guidance: guidance,
      hook: Antigravity.identity_hook_source()
    }

    case run(destination, action, request) do
      {:ok, _} -> :ok
      {:error, _} -> {:error, :antigravity_identity_hook_unverified}
    end
  end

  defp command(action, request) do
    ["/usr/bin/python3", "-I", "-c", @script, action, JSON.encode!(request)]
    |> Enum.map(&Support.shell_quote/1)
  end
end
