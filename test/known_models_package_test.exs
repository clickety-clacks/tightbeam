defmodule Tightbeam.KnownModelsPackageTest do
  use Tightbeam.TestCase, async: false

  @root Path.expand("..", __DIR__)
  @asset "priv/known-models-v1.json"
  @model "gpt-5.6-sol"
  @supplied Path.join(__DIR__, "fixtures/known-models/supplied.json")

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
    supplied = File.read!(@supplied)

    assert get_in(JSON.decode!(seed), ["harnesses", "codex", @model]) !=
             get_in(JSON.decode!(supplied), ["harnesses", "codex", @model])

    supplied_path = Path.join(scratch, "supplied.json")
    File.write!(supplied_path, supplied)

    for {source, input, expected_bytes} <- [
          {"seed", nil, seed},
          {"input", supplied_path, supplied}
        ] do
      {output, status} = assemble(checkout, scratch, input)
      assert status == 0, "assembling #{source} catalog failed\n#{output}"

      digest = Base.encode16(:crypto.hash(:sha256, expected_bytes), case: :lower)
      selection = "Known-model catalog source=#{source} sha256=#{digest}"
      assert selection in String.split(output, "\n")

      assert [archive] = package_archives(checkout)
      archive_digest = file_digest(archive)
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
      IO.puts(JSON.encode!(row))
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

      expected_row = get_in(JSON.decode!(expected_bytes), ["harnesses", "codex", @model])
      assert is_map(expected_row)
      assert JSON.decode!(String.trim(runtime)) == expected_row
      IO.puts("#{selection} archive_sha256=#{archive_digest} lookup=#{String.trim(runtime)}")
      File.rm_rf!(extracted)
    end

    invalid = Path.join(scratch, "invalid.json")
    File.write!(invalid, ~s({"version":0,"harnesses":{}}))
    {output, status} = assemble(checkout, scratch, invalid)
    assert status != 0, output
    assert output =~ "invalid_catalog"
    assert package_archives(checkout) == []
    IO.puts("Known-model catalog invalid input refused (exit #{status}); no package produced")
  end

  defp assemble(checkout, scratch, input) do
    System.cmd("sh", ["-c", "umask 022 && exec sh packaging/assemble.sh"],
      cd: checkout,
      stderr_to_stdout: true,
      env: [
        {"GIT_CEILING_DIRECTORIES", scratch},
        {"GITHUB_EVENT_NAME", nil},
        {"TIGHTBEAM_KNOWN_MODELS_INPUT", input},
        {"TIGHTBEAM_BASE_DIR", scratch}
      ]
    )
  end

  defp package_archives(checkout),
    do: Path.wildcard(Path.join(checkout, "_build/npm/tightbeam-*.tgz"))

  defp file_digest(path) do
    path
    |> File.stream!(1_048_576)
    |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end

  defp run!(command, args, opts) do
    {output, status} = System.cmd(command, args, Keyword.put(opts, :stderr_to_stdout, true))
    assert status == 0, "#{command} #{inspect(args)} exited #{status}\n#{output}"
    output
  end
end
