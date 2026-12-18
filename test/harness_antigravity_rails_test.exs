defmodule Tightbeam.Harness.Antigravity.RailsTest do
  use Tightbeam.TestCase, async: false

  import ExUnit.CaptureLog

  alias Tightbeam.Harness.Antigravity.Rails

  @call %{
    "kind" => "execute",
    "rawInput" => %{"CommandLine" => "private-command-fixture"}
  }

  @tag :tmp_dir
  test "an invalid matcher conservatively denies without logging matcher or request text", %{
    tmp_dir: root
  } do
    for {suffix, cause} <- [{"(", "unclosed_group"}, {"[", "unclosed_character_class"}] do
      matcher = "private-matcher-fixture" <> suffix
      load_rule!(root, matcher)

      log = capture_log(fn -> refute Rails.allow?(@call, root, root, root) end)

      assert [[_, offset]] =
               Regex.scan(~r/Antigravity rail matcher is invalid at byte (\d+)/, log)

      assert offset == Integer.to_string(byte_size(matcher))
      assert log =~ "(#{cause})"
      refute log =~ "private-matcher-fixture"
      refute log =~ "private-command-fixture"
    end
  end

  @tag :tmp_dir
  test "failure to write the request denies with only the filesystem error", %{tmp_dir: root} do
    load_rule!(root, "Bash")
    home = Path.join(root, "private-missing-home")

    log = capture_log(fn -> refute Rails.allow?(@call, root, home, root) end)

    assert log =~ "Antigravity rail request write failed (enoent)"
    refute log =~ home
    refute log =~ "private-command-fixture"
  end

  @tag :tmp_dir
  test "a cleanup failure records the filesystem error and preserves the gate result", %{
    tmp_dir: root
  } do
    load_rule!(root, "Bash")
    binary = Path.join(root, "tightbeam")

    File.write!(binary, ~S"""
    #!/bin/sh
    cat >/dev/null
    for request in "$HOME"/.rail-request-*; do
      rm "$request" && mkdir "$request" || exit 2
    done
    exit 1
    """)

    File.chmod!(binary, 0o700)

    log = capture_log(fn -> assert Rails.allow?(@call, root, root, root) end)

    assert log =~ ~r/Antigravity rail request cleanup failed \((eperm|eisdir)\)/
    refute log =~ root
    refute log =~ "private-command-fixture"
  end

  @tag :tmp_dir
  test "local rail execution threads host adapter PATH, TIGHTBEAM_BASE_DIR and GH_CONFIG_DIR while keeping HOME isolated",
       %{tmp_dir: root} do
    base_dir = Path.join(root, "base")
    cli_bin = Path.join(base_dir, "bin")
    tools_bin = Path.join(root, "tools-bin")
    antigravity_home = Path.join(root, "antigravity-home")
    observed_file = Path.join(root, "observed-env.txt")

    for dir <- [base_dir, cli_bin, tools_bin, antigravity_home] do
      File.mkdir_p!(dir)
      File.chmod!(dir, 0o700)
    end

    load_rule!(root, "Bash")

    # Stub `gh` in host adapter tools_bin (ahead of /usr/bin)
    gh_stub = Path.join(tools_bin, "gh")
    File.write!(gh_stub, "#!/bin/sh\necho modern-gh\n")
    File.chmod!(gh_stub, 0o700)

    # Stub `tightbeam` in cli_bin that verifies PATH, TIGHTBEAM_BASE_DIR, TIGHTBEAM_HOME, GH_CONFIG_DIR, HOME
    tb_stub = Path.join(cli_bin, "tightbeam")

    File.write!(tb_stub, """
    #!/bin/sh
    cat >/dev/null
    {
      printf 'HOME=%s\\n' "$HOME"
      printf 'TIGHTBEAM_BASE_DIR=%s\\n' "$TIGHTBEAM_BASE_DIR"
      printf 'TIGHTBEAM_HOME=%s\\n' "$TIGHTBEAM_HOME"
      printf 'GH_CONFIG_DIR=%s\\n' "$GH_CONFIG_DIR"
      printf 'GH_BIN=%s\\n' "$(command -v gh)"
    } > "#{observed_file}"
    exit 1
    """)

    File.chmod!(tb_stub, 0o700)

    adapter_path = "#{cli_bin}:#{tools_bin}:/usr/bin:/bin"

    assert Rails.allow?(
             @call,
             root,
             antigravity_home,
             cli_bin,
             nil,
             path: adapter_path,
             base_dir: base_dir
           )

    observed = File.read!(observed_file)
    assert observed =~ "HOME=#{antigravity_home}\n"
    assert observed =~ "TIGHTBEAM_BASE_DIR=#{base_dir}\n"
    assert observed =~ "TIGHTBEAM_HOME=#{base_dir}\n"
    assert observed =~ "GH_CONFIG_DIR=#{Tightbeam.GithubAuth.config_dir(base_dir)}\n"
    assert observed =~ "GH_BIN=#{gh_stub}\n"
  end

  @tag :tmp_dir
  test "satellite target_runtime rail action threads env and expands ambient PATH", %{
    tmp_dir: root
  } do
    alias Tightbeam.Harness.Antigravity.Target

    base_dir = Path.join(root, "remote-base")
    cli_bin = Path.join(base_dir, "bin")
    ambient_tools = Path.join(root, "ambient-tools")
    home = Path.join(root, "antigravity-home")
    gemini = Path.join(home, ".gemini")
    config = Path.join(gemini, "antigravity-cli")
    observed_file = Path.join(root, "satellite-rail-env.txt")

    for dir <- [base_dir, cli_bin, ambient_tools, home, gemini, config] do
      File.mkdir_p!(dir)
      File.chmod!(dir, 0o700)
    end

    gh_stub = Path.join(ambient_tools, "gh")
    File.write!(gh_stub, "#!/bin/sh\necho satellite-gh\n")
    File.chmod!(gh_stub, 0o700)

    request = %{
      command: """
      {
        printf 'HOME=%s\\n' "$HOME"
        printf 'TIGHTBEAM_BASE_DIR=%s\\n' "$TIGHTBEAM_BASE_DIR"
        printf 'TIGHTBEAM_HOME=%s\\n' "$TIGHTBEAM_HOME"
        printf 'GH_CONFIG_DIR=%s\\n' "$GH_CONFIG_DIR"
        printf 'GH_BIN=%s\\n' "$(command -v gh)"
      } > "#{observed_file}"
      """,
      input: ~s({"tool_name":"Bash","tool_input":{"command":"gh status"}}),
      cwd: root,
      home: home,
      environment: %{
        "PATH" => "#{cli_bin}:#{ambient_tools}:/usr/bin:/bin",
        "HOME" => home,
        "TIGHTBEAM_BASE_DIR" => base_dir,
        "TIGHTBEAM_HOME" => base_dir,
        "GH_CONFIG_DIR" => Tightbeam.GithubAuth.config_dir(base_dir)
      }
    }

    assert {:ok, %{"allowed" => true}} = Target.stream(nil, "rail", request)
    observed = File.read!(observed_file)
    assert observed =~ "HOME=#{home}\n"
    assert observed =~ "TIGHTBEAM_BASE_DIR=#{base_dir}\n"
    assert observed =~ "TIGHTBEAM_HOME=#{base_dir}\n"
    assert observed =~ "GH_CONFIG_DIR=#{Tightbeam.GithubAuth.config_dir(base_dir)}\n"
    assert observed =~ "GH_BIN=#{gh_stub}\n"

    # Also verify $PATH expansion in target_runtime.py when toolchain_dirs is absent
    old_path = System.get_env("PATH")
    System.put_env("PATH", "#{ambient_tools}:/usr/bin:/bin")

    on_exit(fn ->
      if is_nil(old_path), do: System.delete_env("PATH"), else: System.put_env("PATH", old_path)
    end)

    expanded_request = put_in(request, [:environment, "PATH"], "#{cli_bin}:$PATH")
    assert {:ok, %{"allowed" => true}} = Target.stream(nil, "rail", expanded_request)
    assert File.read!(observed_file) =~ "GH_BIN=#{gh_stub}\n"
  end

  defp load_rule!(root, matcher) do
    dir = Path.join(root, "identity/rails")
    File.mkdir_p!(dir)

    File.write!(Path.join(dir, "fixture.toml"), """
    [[statute]]
    name = "fixture-gate"
    on = "tool-call"
    mode = "gate"
    text = "Fixture gate."
    tool = "#{matcher}"
    archetypes = ["*"]
    action = "git-stash"
    """)

    assert [_] = Tightbeam.Rails.load!(root)
  end
end
