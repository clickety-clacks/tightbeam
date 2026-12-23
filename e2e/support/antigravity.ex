defmodule Tightbeam.E2E.Antigravity do
  @moduledoc "The real Antigravity CLI for a test, signed in with a placeholder."

  import ExUnit.Assertions

  alias Tightbeam.E2E

  @doc """
  The pinned agy release for this platform, fetched once per run from its pinned
  URL (outside the sandbox) and checked against the checksums in
  priv/antigravity/releases.json, as the gateway's own provisioning does.
  """
  def install! do
    repo = Path.expand("../..", __DIR__)

    releases =
      repo |> Path.join("priv/antigravity/releases.json") |> File.read!() |> JSON.decode!()

    platform = platform()

    release =
      Enum.find(releases, &(&1["platform"] == platform and Map.has_key?(&1, "url"))) ||
        flunk("no pinned agy release with a download for #{platform}")

    dir = Path.join([E2E.config().run_root, "antigravity-cli", release["version"]])
    agy = Path.join(dir, "agy")

    :global.trans({__MODULE__, :install}, fn ->
      unless File.regular?(agy) and digest(agy, :sha256) == release["sha256"] do
        File.mkdir_p!(dir)
        archive = Path.join(dir, "release.tar.gz")
        curl = System.find_executable("curl") || flunk("no curl on PATH")

        {out, code} =
          System.cmd(curl, ["-fsSL", "--max-time", "600", "-o", archive, release["url"]],
            stderr_to_stdout: true
          )

        assert code == 0, "downloading agy failed (exit #{code}): #{out}"
        assert digest(archive, :sha512) == release["sha512"], "agy archive checksum mismatch"

        extracted = Path.join(dir, "antigravity")
        File.rm(extracted)

        :ok =
          :erl_tar.extract(String.to_charlist(archive), [
            :compressed,
            {:cwd, String.to_charlist(dir)},
            {:files, [~c"antigravity"]}
          ])

        assert digest(extracted, :sha256) == release["sha256"], "agy executable checksum mismatch"
        File.chmod!(extracted, 0o700)
        File.rename!(extracted, agy)
        File.rm!(archive)
      end
    end)

    agy
  end

  defp platform do
    cpu = :erlang.system_info(:system_architecture) |> to_string() |> String.split("-") |> hd()

    case {:os.type(), cpu} do
      {{:unix, :linux}, cpu} when cpu in ["x86_64", "amd64"] -> "linux_x86_64"
      {{:unix, :linux}, cpu} when cpu in ["aarch64", "arm64"] -> "linux_arm64"
      {{:unix, :darwin}, cpu} when cpu in ["aarch64", "arm64"] -> "darwin_arm64"
      other -> flunk("no pinned agy for #{inspect(other)}")
    end
  end

  defp digest(path, algorithm) do
    path
    |> File.stream!(65_536)
    |> Enum.reduce(:crypto.hash_init(algorithm), &:crypto.hash_update(&2, &1))
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end

  @doc "A Gemini model the CLI lists itself. `cli!` runs the packaged CLI."
  def model(cli!, tries \\ 180) do
    listed = cli!.(["list"])

    models =
      for %{"model" => "gemini-" <> _ = model} <-
            listed
            |> JSON.decode!()
            |> get_in(["models", E2E.machine(), "antigravity"])
            |> List.wrap(),
          do: model

    case models do
      [model | _] ->
        model

      [] ->
        assert tries > 0, "agy listed no Gemini model: #{listed}"
        Process.sleep(1_000)
        model(cli!, tries - 1)
    end
  end
end
