defmodule Tightbeam.BaseDirTest do
  # Mutates process env, so it must not run beside tests that read it. Uses the
  # project's global-state template rather than `async: false` directly.
  use Tightbeam.TestCase, async: false

  alias Tightbeam.BaseDir

  setup do
    original = {System.get_env("TIGHTBEAM_BASE_DIR"), System.get_env("TIGHTBEAM_HOME")}

    on_exit(fn ->
      {base, home} = original

      if base,
        do: System.put_env("TIGHTBEAM_BASE_DIR", base),
        else: System.delete_env("TIGHTBEAM_BASE_DIR")

      if home,
        do: System.put_env("TIGHTBEAM_HOME", home),
        else: System.delete_env("TIGHTBEAM_HOME")
    end)

    System.delete_env("TIGHTBEAM_BASE_DIR")
    System.delete_env("TIGHTBEAM_HOME")
    :ok
  end

  test "server configuration and standalone tools preserve their own precedence" do
    original_release = System.get_env("RELEASE_ROOT")
    original_config = Application.fetch_env(:tightbeam, :base_dir)

    on_exit(fn ->
      set_env("RELEASE_ROOT", original_release)

      case original_config do
        {:ok, base} -> Application.put_env(:tightbeam, :base_dir, base)
        :error -> Application.delete_env(:tightbeam, :base_dir)
      end
    end)

    default = Path.join(System.user_home!(), ".tightbeam")

    for base <- [nil, "", "/fixture/base"],
        home <- [nil, "", "/fixture/home"],
        release <- [nil, "/fixture/release"],
        configured <- [nil, "/fixture/configured"] do
      set_env("TIGHTBEAM_BASE_DIR", base)
      set_env("TIGHTBEAM_HOME", home)
      set_env("RELEASE_ROOT", release)

      runtime = Config.Reader.read!("config/runtime.exs", env: :prod, target: :host)
      override = get_in(runtime, [:tightbeam, :base_dir])
      assert override == base

      if selected = override || configured,
        do: Application.put_env(:tightbeam, :base_dir, selected),
        else: Application.delete_env(:tightbeam, :base_dir)

      assert BaseDir.configured() == (base || configured || default)

      for explicit <- [nil, "", "/fixture/explicit"] do
        assert BaseDir.resolve(explicit) == (explicit || base || home || default)
      end

      if base do
        assert BaseDir.required_override!() == base
      else
        assert_raise System.EnvError, fn -> BaseDir.required_override!() end
      end
    end
  end

  defp set_env(name, nil), do: System.delete_env(name)
  defp set_env(name, value), do: System.put_env(name, value)
end
