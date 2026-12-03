defmodule Tightbeam.GithubAuthTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.GithubAuth

  test "config_dir is one shared dir under auth, not per-hostname" do
    assert GithubAuth.config_dir("/base") == "/base/auth/github/gh"
  end

  test "env pins GH_CONFIG_DIR unconditionally" do
    assert GithubAuth.env("/base") == [{"GH_CONFIG_DIR", "/base/auth/github/gh"}]
  end

  @tag :tmp_dir
  test "protocol lookup keeps the optional result and reports an unexpected command exit", ctx do
    previous_path = System.get_env("PATH")
    System.put_env("PATH", ctx.tmp_dir)

    on_exit(fn ->
      if previous_path, do: System.put_env("PATH", previous_path), else: System.delete_env("PATH")
    end)

    git = Path.join(ctx.tmp_dir, "git")
    File.write!(git, "#!/bin/sh\nexit 0\n")
    File.chmod!(git, 0o700)

    for {status, protocol, expected_log} <- [
          {0, "https", ""},
          {1, nil, ""},
          {23, nil, "GitHub protocol lookup failed (exit 23)"}
        ] do
      gh = Path.join(ctx.tmp_dir, "gh")

      File.write!(gh, """
      #!/bin/sh
      case "$1" in
        auth) exit 0 ;;
        api) printf 'fixture-account'; exit 0 ;;
        config) printf '#{protocol || "ghp_private_fixture"}'; exit #{status} ;;
      esac
      """)

      File.chmod!(gh, 0o700)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:ok, %{git_protocol: ^protocol}} =
                   GithubAuth.probe(ctx.tmp_dir, "github.com", "https://github.com/example/repo")
        end)

      if expected_log == "", do: assert(log == ""), else: assert(log =~ expected_log)
      refute log =~ "ghp_private_fixture"
      refute log =~ ctx.tmp_dir
    end
  end

  test "hostname recognizes github.com remotes in every git URL form" do
    assert GithubAuth.hostname("https://github.com/org/repo.git") == "github.com"
    assert GithubAuth.hostname("http://github.com/org/repo") == "github.com"
    assert GithubAuth.hostname("ssh://git@github.com/org/repo.git") == "github.com"
    assert GithubAuth.hostname("git@github.com:org/repo.git") == "github.com"
    assert GithubAuth.hostname("https://gist.github.com/org/id") == "gist.github.com"
  end

  test "hostname rejects non-github and malformed remotes" do
    assert GithubAuth.hostname("https://gitlab.com/org/repo.git") == nil
    assert GithubAuth.hostname("git@bitbucket.org:org/repo.git") == nil
    # A lookalike suffix is not a subdomain.
    assert GithubAuth.hostname("https://notgithub.com/org/repo") == nil
    assert GithubAuth.hostname("/local/path/repo.git") == nil
    assert GithubAuth.hostname(nil) == nil
  end

  test "scrub_detail redacts every github token shape and credentialed URL" do
    assert GithubAuth.scrub_detail("token ghp_abc123 leaked") == "token [redacted] leaked"

    assert GithubAuth.scrub_detail("gho_abc ghu_abc ghs_abc ghr_abc") ==
             "[redacted] [redacted] [redacted] [redacted]"

    assert GithubAuth.scrub_detail("fine github_pat_11ABC_def failed") ==
             "fine [redacted] failed"

    assert GithubAuth.scrub_detail("https://user:secret@github.com/org/repo.git") ==
             "https://[redacted]@github.com/org/repo.git"

    # Any scheme, not just https — parity with the Rust scrubber.
    assert GithubAuth.scrub_detail("http://user:secret@github.com/org/repo.git") ==
             "http://[redacted]@github.com/org/repo.git"

    assert GithubAuth.scrub_detail("ssh://user:secret@github.com/org/repo.git") ==
             "ssh://[redacted]@github.com/org/repo.git"

    # Token-as-username: the token substring itself is redacted.
    assert GithubAuth.scrub_detail("https://gho_secret123@github.com/org/repo.git") ==
             "https://[redacted]@github.com/org/repo.git"
  end

  # The same inputs and outputs as the Rust scrubber's layout test in
  # cli/src/github_auth/redact.rs; the two sides must agree byte for byte.
  test "scrub_detail keeps multi-line layout like the Rust scrubber" do
    assert GithubAuth.scrub_detail(
             "  remote: denied\n\tfatal: https://u:ghp_fixture_LAYOUT@github.com/o/r.git\n\nhint:  retry  "
           ) == "remote: denied\n\tfatal: https://[redacted]@github.com/o/r.git\n\nhint:  retry"

    assert GithubAuth.scrub_detail("see https://github.com/o/r:1@x") ==
             "see https://github.com/o/r:1@x"
  end

  test "classify_api_failure matches the Rust classifier's contract" do
    # The sentinel phrases that previously classified differently per side.
    assert GithubAuth.classify_api_failure("invalid oauth token") == :needs_onboarding

    assert GithubAuth.classify_api_failure("You are not logged into any accounts") ==
             :needs_onboarding

    assert GithubAuth.classify_api_failure("HTTP 401 unauthorized") == :needs_onboarding
    assert GithubAuth.classify_api_failure("missing required scope") == :insufficient_scope
    assert GithubAuth.classify_api_failure("HTTP 403 Forbidden") == :insufficient_scope
    assert GithubAuth.classify_api_failure("connection reset by peer") == :unknown
  end
end
