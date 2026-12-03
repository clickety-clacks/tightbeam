defmodule Tightbeam.ApplicationDefaultsTest do
  # apply_installed_defaults/2 must derive the no-preference boot default from
  # what the box can ACTUALLY RUN (installed AND onboarded), not merely what is
  # on PATH. A reproduced failure had BOTH
  # CLIs installed, ONLY codex onboarded -> registry-order claude + claude-sonnet-5,
  # a dead default whose first turn cannot run.
  use Tightbeam.TestCase, async: false

  import ExUnit.CaptureLog

  alias Tightbeam.{Credentials, Harness, Model}

  setup do
    base = Path.join(System.tmp_dir!(), "tb_defaults_#{System.unique_integer([:positive])}")
    File.mkdir_p!(base)
    on_exit(fn -> File.rm_rf!(base) end)

    # No-preference boot: neither env override may be set for these assertions.
    prev_default_harness = Application.get_env(:tightbeam, :default_harness)
    prev_default_model = Application.get_env(:tightbeam, :default_model)
    Application.delete_env(:tightbeam, :default_harness)
    Application.delete_env(:tightbeam, :default_model)

    on_exit(fn ->
      restore(:default_harness, prev_default_harness)
      restore(:default_model, prev_default_model)
    end)

    %{base: base}
  end

  defp restore(key, nil), do: Application.delete_env(:tightbeam, key)
  defp restore(key, value), do: Application.put_env(:tightbeam, key, value)

  # Write the same regular credential plus metadata that a real onboard leaves,
  # so Credentials.kind_at reads a non-:none kind for the provider.
  defp onboard!(base, provider) do
    machine = Tightbeam.Placement.local_host_name()
    credential = Credentials.credential_path(base, machine, provider)
    meta = Path.join([Path.dirname(credential), ".tightbeam", "credential.json"])

    File.mkdir_p!(Path.dirname(meta))
    File.write!(credential, "test-credential")

    File.write!(
      meta,
      JSON.encode!(%{
        "provider" => to_string(provider),
        "onboarded" => true,
        "kind" => "subscription"
      })
    )
  end

  defp config(base), do: %{base_dir: base, default_harness: nil, default_model: nil}

  test "both CLIs installed but ONLY codex onboarded -> defaults to codex, not sonnet", %{
    base: base
  } do
    onboard!(base, :openai)

    updated = Tightbeam.Application.apply_installed_defaults(config(base), [:claude, :codex])

    assert updated.default_harness == :codex
    assert updated.default_model == Harness.module!(:codex).default_model()
    refute updated.default_model == Harness.module!(:claude).default_model()
  end

  test "Doctor reports the startup model for the sole onboarded harness", %{base: base} do
    onboard!(base, :openai)
    installed = [:claude, :codex]

    assert Mix.Tasks.Tightbeam.Doctor.boot_defaults(base, installed) ==
             Tightbeam.Application.apply_installed_defaults(config(base), installed)
  end

  test "an installed native harness can be the fallback without generic credentials", %{
    base: base
  } do
    defaults = Tightbeam.Application.apply_installed_defaults(config(base), [:antigravity])

    assert defaults.default_harness == :antigravity
    assert defaults.default_model == Harness.module!(:antigravity).default_model()
  end

  test "an installed native harness preserves an explicit managed default", %{base: base} do
    defaults =
      Tightbeam.Application.apply_installed_defaults(config(base), [:antigravity, :codex],
        harness: :codex
      )

    assert defaults.default_harness == :codex
    assert defaults.default_model == Harness.module!(:codex).default_model()
  end

  test "Doctor leaves native sign-in unverified without generic credentials", %{base: base} do
    assert Mix.Tasks.Tightbeam.Doctor.local_credential_state(base, :antigravity) ==
             :native_unverified
  end

  test "Doctor and runtime share all fields of the configured default model", %{base: base} do
    settings = %{
      "TIGHTBEAM_DEFAULT_MODEL" => "fixture-model",
      "TIGHTBEAM_DEFAULT_EFFORT" => "high",
      "TIGHTBEAM_DEFAULT_CONTEXT" => "1m"
    }

    for {name, value} <- settings do
      original = System.get_env(name)
      System.put_env(name, value)

      on_exit(fn ->
        if original, do: System.put_env(name, original), else: System.delete_env(name)
      end)
    end

    runtime = Config.Reader.read!("config/runtime.exs", env: :prod, target: :host)
    model = get_in(runtime, [:tightbeam, :default_model])
    Application.put_env(:tightbeam, :default_model, model)
    installed = [:codex]

    assert model == Model.new("fixture-model", effort: "high", context: "1m")

    assert Mix.Tasks.Tightbeam.Doctor.boot_defaults(base, installed) ==
             Tightbeam.Application.apply_installed_defaults(config(base), installed)
  end

  test "the sole-onboarded derivation is logged conspicuously and names the available harness", %{
    base: base
  } do
    onboard!(base, :openai)

    log =
      capture_log(fn ->
        Tightbeam.Application.apply_installed_defaults(config(base), [:claude, :codex])
      end)

    assert log =~ "codex is the only onboarded"
  end

  test "claude-only onboarded keeps claude (no regression)", %{base: base} do
    onboard!(base, :anthropic)

    updated = Tightbeam.Application.apply_installed_defaults(config(base), [:claude, :codex])

    assert updated.default_harness == :claude
    assert updated.default_model == Harness.module!(:claude).default_model()
  end

  test "both onboarded keeps registry-order default (no regression)", %{base: base} do
    onboard!(base, :anthropic)
    onboard!(base, :openai)

    updated = Tightbeam.Application.apply_installed_defaults(config(base), [:claude, :codex])

    assert updated.default_harness == Harness.default().id()
  end

  test "none onboarded falls back to the installed-based default without crashing", %{base: base} do
    # No credentials written: readiness will report NOT READY; boot must still
    # pick a default rather than crash.
    updated = Tightbeam.Application.apply_installed_defaults(config(base), [:claude, :codex])

    assert updated.default_harness == Harness.default().id()
    assert %Model{} = updated.default_model
  end

  test "a single installed harness that is NOT onboarded is still chosen (fallback preserved)", %{
    base: base
  } do
    updated = Tightbeam.Application.apply_installed_defaults(config(base), [:codex])

    assert updated.default_harness == :codex
  end
end
