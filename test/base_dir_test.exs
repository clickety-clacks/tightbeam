defmodule Tightbeam.BaseDirTest do
  # Mutates process env, so it must not run beside tests that read it. Uses the
  # project's global-state template rather than `async: false` directly — the
  # convention is enforced by TestCaseTest, which caught this file.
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

  test "TIGHTBEAM_BASE_DIR wins, which is the case that was broken" do
    # `mix tightbeam.init` read TIGHTBEAM_HOME only, so with BASE_DIR set it
    # initialized a different org than the service would boot: the identity repo
    # landed in ~/.tightbeam while the gateway ran against the requested path with
    # no repo in it, after reporting success.
    System.put_env("TIGHTBEAM_BASE_DIR", "/tmp/from-base-dir")
    System.put_env("TIGHTBEAM_HOME", "/tmp/from-home")

    assert BaseDir.resolve() == "/tmp/from-base-dir"
  end

  test "TIGHTBEAM_HOME is honoured when BASE_DIR is unset" do
    System.put_env("TIGHTBEAM_HOME", "/tmp/from-home")
    assert BaseDir.resolve() == "/tmp/from-home"
  end

  test "falls back to ~/.tightbeam when neither is set" do
    assert BaseDir.resolve() == Path.join(System.user_home!(), ".tightbeam")
    assert BaseDir.default() == Path.join(System.user_home!(), ".tightbeam")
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

      assert BaseDir.configured() == (base || configured || BaseDir.default())

      for explicit <- [nil, "", "/fixture/explicit"] do
        assert BaseDir.resolve(explicit) == (explicit || base || home || BaseDir.default())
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

  test "exactly ONE resolver exists — the actual invariant" do
    # The defect was not one wrong lookup: it was four independent resolvers that
    # disagreed, so asserting any single one behaves correctly would not have caught
    # it. What must hold is that only one place interprets these variables.
    #
    # This reads source rather than calling functions, deliberately: the resolvers
    # were `defp`, unreachable from a test, which is part of why they drifted
    # unnoticed. A behavioural test cannot see a private duplicate; this can.
    #
    # It scans `lib/` only, and that limit cost us: the CLI had THREE more resolvers
    # in Rust, none of them reading TIGHTBEAM_BASE_DIR, and this assertion could not
    # see them. A later smoke run found them when `tightbeam
    # onboard` dispatched to an unrelated org. The Rust half of the invariant lives
    # where it can see — `cli/src/base_dir.rs`, `exactly_one_resolver_exists_in_the_cli`
    # — and both halves must agree on precedence, empty strings included.
    readers =
      (Path.wildcard("lib/**/*.ex") ++ ["config/runtime.exs"])
      |> Enum.reject(&(Path.basename(&1) == "base_dir.ex"))
      |> Enum.filter(fn file ->
        source = File.read!(file)

        Enum.any?(["TIGHTBEAM_BASE_DIR", "TIGHTBEAM_HOME"], fn name ->
          String.contains?(source, ~s|get_env("#{name}")|) or
            String.contains?(source, ~s|fetch_env!("#{name}")|)
        end)
      end)

    assert readers == [],
           """
           base_dir must be resolved only by Tightbeam.BaseDir, but these files read \
           the environment directly: #{inspect(readers)}

           Two resolvers can disagree, and when they did, `mix tightbeam.init` \
           initialized one org while the service booted another — reporting success \
           both times. Delegate to Tightbeam.BaseDir.resolve/0 instead.
           """
  end
end
