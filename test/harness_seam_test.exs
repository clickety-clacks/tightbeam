defmodule Tightbeam.HarnessSeamTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{Harness, Homes}

  test "unknown harnesses raise and the fixture follows the runtime default path" do
    assert_raise ArgumentError, ~r/unknown harness "nonesuch"/, fn ->
      Harness.parse!("nonesuch")
    end

    previous = System.get_env("TIGHTBEAM_DEFAULT_HARNESS")
    System.put_env("TIGHTBEAM_DEFAULT_HARNESS", "fixture")

    on_exit(fn ->
      if previous,
        do: System.put_env("TIGHTBEAM_DEFAULT_HARNESS", previous),
        else: System.delete_env("TIGHTBEAM_DEFAULT_HARNESS")
    end)

    config = Config.Reader.read!("config/runtime.exs", env: :prod)
    assert get_in(config, [:tightbeam, :default_harness]) == :fixture
  end

  test "running model tuning capability belongs to the harness registry" do
    assert Harness.running_model_tuning_supported?(:claude)
    assert Harness.running_model_tuning_supported?(:codex)
    refute Harness.running_model_tuning_supported?(:pi)
    refute Harness.running_model_tuning_supported?(:cursor)
    refute Harness.running_model_tuning_supported?("unknown")
  end

  test "the shipped offline registry is the production registry projection" do
    rows =
      Application.app_dir(:tightbeam, "priv/harness_registry.json")
      |> File.read!()
      |> JSON.decode!()

    enabled_rows = Enum.reject(rows, &(&1["enabled"] == false))
    modules = Enum.map(enabled_rows, &(&1["module"] |> String.split(".") |> Module.concat()))
    assert modules == Enum.reject(Harness.all(), &(&1 == Harness.Fixture))

    projected = Map.new(JSON.decode!(Harness.cli_registry()), &{&1["wire_name"], &1})

    Enum.zip(enabled_rows, modules)
    |> Enum.each(fn {row, module} ->
      projection = Map.fetch!(projected, module.wire_name())
      providers = Enum.map(row["providers"], &Map.delete(&1, "setup"))

      assert row |> Map.drop(~w(module enabled setup_order setup_namespace_env providers)) ==
               JSON.decode!(module.wire_projection())

      assert projection["providers"] == providers

      assert Enum.sort(Enum.map(providers, & &1["id"])) ==
               module
               |> Harness.credential_providers()
               |> Enum.map(&Atom.to_string/1)
               |> Enum.sort()
    end)

    assert Enum.find(rows, &(&1["wire_name"] == "cursor"))["enabled"] == false
  end

  test "fixture fetches a catalog and reconciles its home through the shared seam" do
    base_dir =
      Path.join(System.tmp_dir!(), "tightbeam-fixture-seam-#{System.unique_integer([:positive])}")

    auth_dir = Homes.home_path(base_dir, "testhost", :fixture)
    home = Homes.home_path(base_dir, "testhost", :fixture)
    File.mkdir_p!(auth_dir)
    File.write!(Path.join(auth_dir, "fixture.json"), "fixture-token")
    File.mkdir_p!(home)
    File.write!(Path.join(home, "durable-session"), "unchanged")
    on_exit(fn -> File.rm_rf!(base_dir) end)

    assert {:ok, [%{family: "fixture-model", context: nil, provider: :fixture_provider}]} =
             Harness.Fixture.fetch_catalog(%{})

    assert %{home_path: ^home} =
             Homes.project(base_dir, %{
               harness: :fixture,
               machine: "testhost",
               rails: nil
             })

    assert File.read!(Path.join(home, "durable-session")) == "unchanged"

    assert File.read!(Path.join(home, "fixture.json")) == "fixture-token"
    assert File.lstat!(Path.join(home, "fixture.json")).type == :regular
    refute File.exists?(Path.join(base_dir, "auth"))
  end

  @tag :tmp_dir
  test "literal scan passes, fails on reintroduction, and cache and route share the projection",
       %{
         tmp_dir: scan_root
       } do
    Enum.each(
      [
        "lib",
        "config",
        "scripts",
        "cli/src",
        "docs/SMOKE.md",
        "priv/harness_registry.json",
        "priv/provider_literal_sites.txt",
        "test/fixtures/harness_seam_legacy_literals.tsv",
        "test/support/client_e2e.ex",
        "test/support/client_e2e",
        "test/harness_conformance_test.exs"
      ],
      fn path ->
        destination = Path.join(scan_root, path)
        File.mkdir_p!(Path.dirname(destination))
        File.cp_r!(path, destination)
      end
    )

    scan = Path.join(scan_root, "scripts/check_harness_seam.sh")

    assert {"", 0} = run_harness_scan(scan, scan_root)

    probe_path = "lib/tightbeam/harness_literal_probe.ex"
    probe = Path.join(scan_root, probe_path)
    registry_path = Path.join(scan_root, "priv/harness_registry.json")
    registry = JSON.decode!(File.read!(registry_path))

    # Exercise occurrence counts even if the repository inventory shrinks to zero.
    baseline_path = Path.join(scan_root, "test/fixtures/harness_seam_legacy_literals.tsv")
    baseline = File.read!(baseline_path)
    name = hd(registry)["wire_name"]
    line = ~s(@value "#{name}")
    baseline_row = Enum.join([probe_path, name, line], "\t")
    File.write!(baseline_path, baseline <> baseline_row <> "\n")

    assert {output, 1} = run_harness_scan(scan, scan_root)
    assert output == "stale harness identity baseline entry: #{baseline_row}\n"

    File.write!(probe, "#{line}\n")
    assert {"", 0} = run_harness_scan(scan, scan_root)

    File.write!(probe, "#{line}\n#{line}\n")
    assert {output, 1} = run_harness_scan(scan, scan_root)
    assert output == "new harness identity literal: #{baseline_row}\n"

    File.write!(baseline_path, baseline)

    File.write!(probe, ~s(defmodule Tightbeam.HarnessLiteralProbe, do: @value "CODEX_HOME"\n))

    assert {_output, 1} = run_harness_scan(scan, scan_root)

    File.rm!(probe)

    File.write!(
      probe,
      """
      defmodule Tightbeam.HarnessLiteralProbe do
        def bad(session), do: case session.harness do
          value -> value
        end
      end
      """
    )

    assert {_output, 1} = run_harness_scan(scan, scan_root)

    File.rm!(probe)

    # A future registration can have different wire and atom names.
    registry = registry ++ [%{"id" => "added_id", "wire_name" => "added-wire-name"}]
    File.write!(registry_path, JSON.encode!(registry))

    injected =
      registry
      |> Enum.flat_map(fn %{"id" => id, "wire_name" => name} ->
        [{name, ~s(@wire_name "#{name}")}, {id, "@adapter_id :#{id}"}]
      end)
      |> Enum.uniq()
      |> Enum.map(fn {name, line} -> {line, Enum.join([probe_path, name, line], "\t")} end)

    File.write!(probe, Enum.map_join(injected, "\n", &elem(&1, 0)))

    assert {output, 1} = run_harness_scan(scan, scan_root)

    expected_additions =
      Enum.map(injected, fn {_source, hit} -> "new harness identity literal: #{hit}" end)

    assert Enum.sort(String.split(output, "\n", trim: true)) == Enum.sort(expected_additions)

    File.rm!(probe)

    # grep, not rg: the test harness's System.cmd PATH carries no rg.
    {calls, 0} =
      System.cmd(
        "grep",
        [
          "-RlE",
          "\\.wire_projection\\(\\)",
          "lib",
          "--exclude-dir=harness"
        ],
        cd: scan_root
      )

    assert calls |> String.split("\n", trim: true) |> Enum.sort() ==
             ["lib/tightbeam/harness.ex"]

    {consumers, 0} =
      System.cmd("grep", ["-RlF", "Tightbeam.Harness.cli_registry()", "lib"], cd: scan_root)

    assert consumers |> String.split("\n", trim: true) |> Enum.sort() ==
             ["lib/tightbeam/boot.ex", "lib/tightbeam/wire/router.ex"]

    assert {"", 1} =
             System.cmd(
               "grep",
               [
                 "-RnE",
                 "\"(wire_name|install_package|cli_binary|process_markers)\"",
                 "lib",
                 "--exclude-dir=harness"
               ],
               cd: scan_root
             )
  end

  defp run_harness_scan(scan, scan_root),
    do: System.cmd(scan, [], cd: scan_root, stderr_to_stdout: true)

  test "claude has no compiled model allowlist or manual catalog filter" do
    source = File.read!(Path.join(File.cwd!(), "lib/tightbeam/harness/claude.ex"))
    refute function_exported?(Tightbeam.Harness.Claude, :adapter_selectable_models, 0)
    refute source =~ "@adapter_selectable_models"
    refute source =~ "claude_selectable_models"
    refute source =~ "keep_selectable"
  end

  test "Claude ACP pin supports Opus 5.5's minimum CLI version" do
    assert Tightbeam.Harness.Claude.adapter_version() == "0.102.0"
  end

  test "claude carries no model alias table" do
    config = Tightbeam.Harness.Claude.session_config(%{}, "guidance")

    refute Map.has_key?(config, :model_option_aliases)
  end
end
