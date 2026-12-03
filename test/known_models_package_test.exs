defmodule Tightbeam.KnownModelsPackageTest do
  use ExUnit.Case, async: false

  @root Path.expand("..", __DIR__)
  @asset "priv/known-models-v1.json"
  @model "gpt-5.6-sol"

  @tag :tmp_dir
  @tag timeout: :timer.minutes(15)
  test "native packages load the seed or supplied catalog from the extracted release", %{
    tmp_dir: scratch
  } do
    scratch = Path.expand(scratch)

    # Assembly cleans its own build tree. Keep it away from the running suite
    # and use checkout permissions for the relay files that ship in the archive.
    File.chmod!(scratch, 0o700)
    checkout = Path.join(scratch, "source")
    File.mkdir!(checkout)
    source_archive = Path.join(scratch, "source.tar")
    run!("git", ["archive", "--output", source_archive, "HEAD"], cd: @root)

    run!("sh", ["-c", ~S(umask 022 && exec tar -xf "$1"), "extract", source_archive],
      cd: checkout
    )

    File.rm!(source_archive)
    File.cp_r!(Path.join(@root, "deps"), Path.join(checkout, "deps"))

    seed = File.read!(Path.join(checkout, @asset))
    seed_capacity = get_in(JSON.decode!(seed), ["harnesses", "codex", @model, "max_input_tokens"])
    assert is_integer(seed_capacity) and seed_capacity > 0

    supplied_capacity = seed_capacity + 1

    supplied =
      seed
      |> JSON.decode!()
      |> put_in(["harnesses", "codex", @model, "max_input_tokens"], supplied_capacity)
      |> JSON.encode!()

    supplied_path = Path.join(scratch, "supplied.json")
    File.write!(supplied_path, supplied)

    for {source, input, expected_bytes, expected_capacity} <- [
          {"seed", nil, seed, seed_capacity},
          {"input", supplied_path, supplied, supplied_capacity}
        ] do
      output =
        run!("sh", ["-c", "umask 022 && exec sh packaging/assemble.sh"],
          cd: checkout,
          env: [
            {"GIT_CEILING_DIRECTORIES", scratch},
            {"GITHUB_EVENT_NAME", nil},
            {"TIGHTBEAM_KNOWN_MODELS_INPUT", input},
            {"TIGHTBEAM_BASE_DIR", scratch}
          ]
        )

      digest = Base.encode16(:crypto.hash(:sha256, expected_bytes), case: :lower)
      assert "Known-model catalog source=#{source} sha256=#{digest}" in String.split(output, "\n")

      assert [archive] = Path.wildcard(Path.join(checkout, "_build/npm/tightbeam-*.tgz"))
      extracted = Path.join(scratch, source)
      File.mkdir!(extracted)
      run!("tar", ["-xzf", archive], cd: extracted)

      release = Path.join(extracted, "tightbeam/release")
      assert [asset] = Path.wildcard(Path.join(release, "lib/tightbeam-*/#{@asset}"))
      assert File.read!(asset) == expected_bytes

      runtime_dir = Path.join(extracted, "state")
      File.mkdir!(runtime_dir)

      expression = """
      Application.load(:tightbeam)
      {:ok, _pid} = Tightbeam.KnownModels.start_link(base_dir: System.fetch_env!("TIGHTBEAM_BASE_DIR"))
      row = Tightbeam.KnownModels.lookup("codex", #{inspect(@model)})
      IO.puts(JSON.encode!(row && row["max_input_tokens"]))
      """

      runtime =
        run!(Path.join(release, "bin/tightbeam_gateway"), ["eval", expression],
          cd: extracted,
          env: [
            {"TIGHTBEAM_BASE_DIR", runtime_dir},
            {"TIGHTBEAM_KNOWN_MODELS", "true"},
            {"TIGHTBEAM_KNOWN_MODELS_REFRESH", "false"}
          ]
        )

      assert JSON.decode!(String.trim(runtime)) == expected_capacity
      File.rm_rf!(extracted)
    end
  end

  defp run!(command, args, opts) do
    {output, status} = System.cmd(command, args, Keyword.put(opts, :stderr_to_stdout, true))
    assert status == 0, "#{command} #{inspect(args)} exited #{status}\n#{output}"
    output
  end
end
