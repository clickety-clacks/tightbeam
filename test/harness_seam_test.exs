defmodule Tightbeam.HarnessSeamTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.Harness

  test "unknown harnesses raise and the fixture follows the runtime default path" do
    assert_raise ArgumentError, ~r/unknown harness "nonesuch"/, fn ->
      Harness.parse!("nonesuch")
    end

    previous = System.get_env("TIGHTBEAM_DEFAULT_HARNESS")
    previous_default = Application.fetch_env(:tightbeam, :default_harness)

    on_exit(fn ->
      if previous,
        do: System.put_env("TIGHTBEAM_DEFAULT_HARNESS", previous),
        else: System.delete_env("TIGHTBEAM_DEFAULT_HARNESS")

      case previous_default do
        {:ok, value} -> Application.put_env(:tightbeam, :default_harness, value)
        :error -> Application.delete_env(:tightbeam, :default_harness)
      end
    end)

    # runtime.exs keeps the name; Harness.default/0 resolves it once the
    # configuration is applied, as at gateway start.
    apply_runtime_default = fn name ->
      System.put_env("TIGHTBEAM_DEFAULT_HARNESS", name)
      config = Config.Reader.read!("config/runtime.exs", env: :prod)
      assert get_in(config, [:tightbeam, :default_harness]) == name

      Application.put_env(
        :tightbeam,
        :default_harness,
        get_in(config, [:tightbeam, :default_harness])
      )
    end

    apply_runtime_default.("fixture")
    assert Harness.default() == Harness.Fixture

    apply_runtime_default.("nonesuch")

    assert_raise ArgumentError, ~r/unknown harness "nonesuch"/, fn ->
      Harness.default()
    end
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

      assert row
             |> Map.drop(
               ~w(module enabled setup_order setup_namespace_env providers adapter optional borrows_sign_ins spawn_probe_rails)
             ) ==
               JSON.decode!(module.wire_projection())

      assert projection["providers"] == providers

      used = module |> Harness.credential_providers() |> Enum.map(&Atom.to_string/1)

      # A harness that borrows its sign-ins onboards none of its own.
      if Harness.borrows_sign_ins?(module) do
        owned = for %{"providers" => owned} <- enabled_rows, %{"id" => id} <- owned, do: id
        assert providers == []
        assert used -- owned == []
      else
        assert Enum.sort(Enum.map(providers, & &1["id"])) == Enum.sort(used)
      end
    end)

    assert Enum.find(rows, &(&1["wire_name"] == "cursor"))["enabled"] == false
  end
end
