defmodule Tightbeam.GithubAuthE2ETest do
  use Tightbeam.TestCase, async: false

  alias Mix.Tasks.Tightbeam.Doctor

  alias Tightbeam.{
    Archetypes,
    DB,
    EventLog,
    GithubAuth,
    Model,
    Org,
    Placement,
    Rails
  }

  @cli_dir Path.expand("../cli", __DIR__)
  @e2e_target_dir Path.join(@cli_dir, "target/github-auth-e2e")
  @remote "https://github.com/example/project.git"
  @secret "ghp_fixture_NEVER_PRINT"

  setup_all do
    {output, status} =
      System.cmd("cargo", ["build", "--release"],
        cd: @cli_dir,
        env: [{"CARGO_TARGET_DIR", @e2e_target_dir}],
        stderr_to_stdout: true
      )

    if status != 0 do
      flunk("isolated real CLI build failed (exit #{status}):\n#{output}")
    end

    cli = Path.join(@e2e_target_dir, "release/tightbeam")

    unless File.regular?(cli) do
      flunk("isolated real CLI build did not produce #{cli}")
    end

    {:ok, cli: cli}
  end

  setup do
    root = Path.join(System.tmp_dir!(), "github-auth-e2e-#{System.unique_integer([:positive])}")
    bin = Path.join(root, "bin")
    local = Path.join(root, "local")
    satellite = Path.join(root, "satellite")
    ambient = Path.join(root, "ambient-gh")
    home = Path.join(root, "home")
    log = Path.join(root, "fixture.log")

    for dir <- [bin, local, satellite, ambient, home], do: File.mkdir_p!(dir)
    File.write!(log, "")
    File.write!(Path.join(ambient, "hosts.yml"), "ambient authorization must never be read\n")
    write_executable!(Path.join(bin, "gh"), gh_fixture())
    write_executable!(Path.join(bin, "git"), git_fixture())

    File.write!(Path.join(local, "gateway.json"), JSON.encode!(%{cliToken: "fixture"}))
    Archetypes.load!(local)
    Rails.load!(local)
    ensure_identity!(local)

    db = :"github_auth_e2e_db_#{System.unique_integer([:positive])}"
    start_supervised!({DB, path: ":memory:", name: db})
    :ok = Org.ensure_schema(db)
    :ok = EventLog.ensure_schema(db)
    :ok = Placement.ensure_schema(db)

    old_url = Application.get_env(:tightbeam, :advertised_url)
    Application.put_env(:tightbeam, :advertised_url, "http://fixture-gateway:4000")

    on_exit(fn ->
      File.rm_rf!(root)
      :persistent_term.erase(Tightbeam.Rails)

      if old_url,
        do: Application.put_env(:tightbeam, :advertised_url, old_url),
        else: Application.delete_env(:tightbeam, :advertised_url)
    end)

    %{
      root: root,
      bin: bin,
      local: local,
      satellite: satellite,
      ambient: ambient,
      home: home,
      log: log,
      db: db
    }
  end

  test "real CLI banks device auth privately and the same bank probes live", ctx do
    {stdout, 0} =
      run_cli(
        ctx,
        ctx.local,
        "live",
        "local-fixture",
        [
          "onboard",
          "github",
          "--hostname",
          "github.com",
          "--remote",
          @remote
        ],
        stderr_to_stdout: false
      )

    result = JSON.decode!(stdout)
    config_dir = GithubAuth.config_dir(ctx.local)
    metadata_path = result["metadata"]
    hosts_path = Path.join(config_dir, "hosts.yml")

    assert result["status"] == "onboarded"
    assert result["storage"] == "file"
    assert result["configDir"] == config_dir
    assert result["gitReady"]

    assert_mode(Path.join(ctx.local, "auth"), 0o700)
    assert_mode(Path.join([ctx.local, "auth", "github"]), 0o700)
    assert_mode(config_dir, 0o700)
    assert_mode(hosts_path, 0o600)
    assert_mode(metadata_path, 0o600)

    metadata = File.read!(metadata_path)
    refute metadata =~ @secret
    assert metadata =~ config_dir
    assert metadata =~ ~s("storage": "file")
    assert metadata =~ ~s("status": "live")

    calls = fixture_calls(ctx)
    assert calls != []
    assert Enum.all?(calls, fn {_program, dir, _args} -> dir == config_dir end)

    login =
      Enum.find(calls, fn {program, _dir, args} -> program == "gh" and args =~ "auth login" end)

    assert {"gh", ^config_dir, login_args} = login

    assert login_args ==
             "auth login --hostname github.com --web --git-protocol https --insecure-storage"

    refute login_args =~ "--with-token"
    refute String.downcase(login_args) =~ "pat"

    assert {:ok, github_status} =
             with_fixture_env(ctx, ctx.local, "live", "local-fixture", fn ->
               GithubAuth.probe(ctx.local, "github.com", @remote)
             end)

    assert github_status.gh_path == Path.join(ctx.bin, "gh")
    assert github_status.storage == "file"
    assert github_status.account == "fixture-user"
    assert github_status.git_protocol == "https"

    {guard_output, 0} =
      run_cli(ctx, ctx.local, "live", "local-fixture", ["github-auth-check"],
        input: tool_call("git clone #{@remote}")
      )

    assert guard_output == ""

    assert Enum.any?(fixture_calls(ctx), fn {program, dir, args} ->
             program == "git" and dir == config_dir and
               args == "ls-remote #{@remote} HEAD"
           end)
  end

  test "satellite cannot borrow local or ambient auth; guard refuses before execution", ctx do
    {_stdout, 0} =
      run_cli(ctx, ctx.local, "live", "local-fixture", ["onboard", "github"],
        stderr_to_stdout: false
      )

    File.write!(ctx.log, "")

    {refusal, 1} =
      run_cli(ctx, ctx.satellite, "live", "satellite-fixture", ["github-auth-check"],
        input: tool_call("git clone #{@remote}")
      )

    satellite_dir = GithubAuth.config_dir(ctx.satellite)
    assert refusal =~ "from host satellite-fixture for github.com"
    assert refusal =~ "failed phase gh auth status"
    assert refusal =~ "needs_onboarding"

    assert refusal =~
             "Run: tightbeam onboard github --hostname github.com --remote #{@remote}"

    assert refusal =~ "Do not paste a PAT into an agent"
    refute refusal =~ @secret
    refute refusal =~ GithubAuth.config_dir(ctx.local)
    refute refusal =~ ctx.ambient

    calls = fixture_calls(ctx)
    assert calls != []
    assert Enum.all?(calls, fn {_program, dir, _args} -> dir == satellite_dir end)
    refute Enum.any?(calls, fn {program, _dir, _args} -> program == "git" end)

    File.write!(ctx.log, "")

    prose =
      tool_call(
        "tightbeam assign --subject work --brief 'Read the gh issue thread at\nhttps://github.com/example/project and summarize'",
        "A description that says git clone https://github.com/example/project.git"
      )

    assert {"", 0} =
             run_cli(
               ctx,
               ctx.satellite,
               "explode",
               "satellite-fixture",
               [
                 "github-auth-check"
               ],
               input: prose
             )

    assert File.read!(ctx.log) == ""

    File.write!(ctx.log, "")

    {named_refusal, 1} =
      run_cli(ctx, ctx.satellite, "live", "satellite-fixture", ["github-auth-check"],
        input: tool_call("git fetch origin")
      )

    assert named_refusal =~ "from host satellite-fixture for github.com"
    assert named_refusal =~ "--remote #{@remote}"

    assert Enum.any?(fixture_calls(ctx), fn {program, dir, args} ->
             program == "git" and dir == satellite_dir and
               args == "config --get remote.origin.url"
           end)

    File.write!(ctx.log, "")

    {nested_refusal, 1} =
      run_cli(ctx, ctx.satellite, "live", "satellite-fixture", ["github-auth-check"],
        input: tool_call("sh -c \"git clone #{@remote}\"")
      )

    assert nested_refusal =~ "from host satellite-fixture for github.com"

    bypasses = [
      {"git fetch https://alice@github.com/example/project.git",
       "https://alice@github.com/example/project.git"},
      {"git fetch https://x-access-token:#{@secret}@github.com/example/project.git",
       "https://[redacted]@github.com/example/project.git"},
      {"git clone https://GitHub.com/example/project.git",
       "https://GitHub.com/example/project.git"},
      {"git push -o foo origin", @remote},
      {"> /tmp/clone.log git clone #{@remote}", @remote},
      {"git submodule update --init", @remote}
    ]

    for {command, repaired_remote} <- bypasses do
      File.write!(ctx.log, "")

      {bypass_refusal, 1} =
        run_cli(ctx, ctx.satellite, "live", "satellite-fixture", ["github-auth-check"],
          input: tool_call(command)
        )

      assert bypass_refusal =~ "from host satellite-fixture for github.com"
      assert bypass_refusal =~ "--remote #{repaired_remote}"
      refute bypass_refusal =~ @secret

      calls = fixture_calls(ctx)

      refute Enum.any?(calls, fn {program, _dir, args} ->
               program == "git" and String.starts_with?(args, "ls-remote ")
             end)

      refute File.read!(ctx.log) =~ @secret
    end

    File.write!(ctx.log, "")

    heredoc = "cat <<'EOF' > /tmp/github-note\ngit clone #{@remote}\nEOF\n"

    assert {"", 0} =
             run_cli(
               ctx,
               ctx.satellite,
               "explode",
               "satellite-fixture",
               [
                 "github-auth-check"
               ],
               input: tool_call(heredoc)
             )

    assert File.read!(ctx.log) == ""
  end

  test "real Rust and Elixir probes agree, redact, and feed secret-free doctor output", ctx do
    {_stdout, 0} =
      run_cli(ctx, ctx.local, "live", "local-fixture", ["onboard", "github"],
        stderr_to_stdout: false
      )

    {git_refusal, 1} =
      run_cli(ctx, ctx.local, "git_fail", "local-fixture", ["github-auth-check"],
        input: tool_call("git fetch #{@remote}")
      )

    assert git_refusal =~ "from host local-fixture for github.com"
    assert git_refusal =~ "failed phase git ls-remote"
    assert git_refusal =~ "git_unready"
    refute git_refusal =~ @secret

    {provider_failure, 1} =
      run_cli(ctx, ctx.local, "api_auth", "local-fixture", ["onboard", "github"], [])

    assert provider_failure =~ "provider_error=[redacted]" or
             provider_failure =~ "invalid oauth token [redacted]"

    refute provider_failure =~ @secret

    credentialed_remote =
      "https://user:#{@secret}@github.com/example/project.git"

    {remote_failure, 1} =
      run_cli(
        ctx,
        ctx.local,
        "git_fail",
        "local-fixture",
        ["onboard", "github", "--remote", credentialed_remote],
        []
      )

    assert remote_failure =~ "https://[redacted]@github.com/example/project.git"
    assert remote_failure =~ "provider_error=[redacted]"
    refute remote_failure =~ @secret

    for {mode, detail, expected} <- [
          {"api_auth", "invalid oauth token", :needs_onboarding},
          {"api_scope", "missing required scope", :insufficient_scope},
          {"api_unknown", "connection reset by peer", :unknown}
        ] do
      {rust_refusal, 1} =
        run_cli(ctx, ctx.local, mode, "local-fixture", ["github-auth-check"],
          input: tool_call("gh issue list --repo example/project")
        )

      assert rust_refusal =~ "failed phase gh api"
      assert rust_refusal =~ "#{expected}:"
      refute rust_refusal =~ @secret
      assert GithubAuth.classify_api_failure(detail) == expected

      assert {:error, ^expected, elixir_detail} =
               with_fixture_env(ctx, ctx.local, mode, "local-fixture", fn ->
                 GithubAuth.probe(ctx.local, "github.com", @remote)
               end)

      refute elixir_detail =~ @secret
    end

    {1, report} =
      with_fixture_env(ctx, ctx.local, "git_fail", "local-fixture", fn ->
        Doctor.evaluate(doctor_catalog(),
          base_dir: ctx.local,
          default_model: Model.new("claude-live", effort: "medium"),
          default_harness: :claude,
          advertised_url: "https://tightbeam.example",
          hosts: %{"local-fixture" => %{ssh: nil, base_dir: ctx.local, cli_bin: nil}},
          local_host_name: "local-fixture",
          cli_bin: Path.join(ctx.local, "bin"),
          credential_state: fn _provider -> :live end,
          harness_binary_probe: fn harness, _cli_bin ->
            {:ok, %{bin: "/fixture/#{harness}", version: "#{harness} 1.0"}}
          end,
          github_remote_url: credentialed_remote
        )
      end)

    github_check = Enum.find(report.checks, &(&1.name == "github_auth:github.com"))
    refute github_check.ok
    assert github_check.detail =~ "git_unready"
    assert github_check.detail =~ "host local-fixture"
    assert github_check.detail =~ "gh #{Path.join(ctx.bin, "gh")}"
    assert github_check.detail =~ "storage file"
    assert report.github.host == "local-fixture"
    assert report.github.gh_path == Path.join(ctx.bin, "gh")
    assert report.github.state == "git_unready"
    assert report.github.storage == "file"

    for rendered <- [Doctor.format(report, :human), Doctor.format(report, :json)] do
      refute rendered =~ @secret
      refute rendered =~ GithubAuth.config_dir(ctx.local)
      assert rendered =~ "[redacted]"
    end

    metadata =
      ctx.local
      |> Path.join("auth/github/github.com/.tightbeam/capability.json")
      |> File.read!()

    refute metadata =~ @secret
    assert metadata =~ GithubAuth.config_dir(ctx.local)
  end

  test "placement projects the host-local bank into local and satellite agents", ctx do
    config = %{
      base_dir: ctx.local,
      db: ctx.db,
      cwd: ctx.root,
      cli_bin: Path.join(ctx.local, "bin"),
      default_model: Model.new("fable"),
      sh_out: fn command ->
        if "node" in command and "-e" in command,
          do: {~s({"bypass_hook_trust":true,"skills":{"config":[]}}), 0},
          else: {"", 0}
      end,
      sh: fn command ->
        if Enum.any?(command, &String.contains?(&1, "credential-harvest")) and
             Enum.any?(command, &String.contains?(&1, "cat")),
           do: {"", 42},
           else: {"", 0}
      end
    }

    local_opts = Placement.adapter_opts!(config, {:codex, "default", "testhost"})
    assert {"GH_CONFIG_DIR", GithubAuth.config_dir(ctx.local)} in local_opts[:env]
    assert {"TIGHTBEAM_MACHINE", "testhost"} in local_opts[:env]

    assert {:ok, _} =
             Placement.register_host(ctx.db, "worker", %{
               ssh: "fixture@worker",
               base_dir: ctx.satellite,
               cli_bin: Path.join(ctx.satellite, "bin")
             })

    remote_opts = Placement.adapter_opts!(config, {:codex, "default", "worker"})

    assert "TIGHTBEAM_MACHINE=worker" in remote_opts[:cmd]
    assert "GH_CONFIG_DIR='#{GithubAuth.config_dir(ctx.satellite)}'" in remote_opts[:cmd]

    projected = inspect([local_opts[:env], remote_opts[:cmd]])
    refute projected =~ @secret
    refute projected =~ ctx.ambient
  end

  @tag timeout: 90_000
  test "a rate-limited account with a valid sign-in is let through and reported as rate limited, not as an invalid token",
       ctx do
    {_stdout, 0} =
      run_cli(ctx, ctx.local, "live", "local-fixture", ["onboard", "github"],
        stderr_to_stdout: false
      )

    # The rate_limit endpoint is not asked: during a real incident it showed
    # core quota left while GitHub refused the account as over its limit.
    # The fixture gh refuses any call to it.

    for mode <- ["auth_rate_limited", "api_rate_limited"] do
      # The sign-in is fine, so the hook lets the command through (exit 0)
      # and says why GitHub API calls will fail.
      for command <- [
            "gh pr list --repo example/project",
            "git push origin HEAD"
          ] do
        {notice, 0} =
          run_cli(ctx, ctx.local, mode, "local-fixture", ["github-auth-check"],
            input: tool_call(command)
          )

        assert notice =~ "rate_limited: "
        assert notice =~ rate_limit_text()
        assert notice =~ "The command is allowed; GitHub API calls fail until the limit resets."
        assert notice =~ "Signing in again will not help"
        refute notice =~ "is invalid"
        refute notice =~ "needs_onboarding"
        refute notice =~ "onboard github"
        refute notice =~ "cannot use GitHub"
        refute notice =~ @secret
      end

      assert {:error, :rate_limited, elixir_detail} =
               with_fixture_env(ctx, ctx.local, mode, "local-fixture", fn ->
                 GithubAuth.probe(ctx.local, "github.com", @remote)
               end)

      assert elixir_detail =~ rate_limit_text()
      refute elixir_detail =~ @secret
    end

    assert GithubAuth.classify_api_failure("gh: API rate limit exceeded (HTTP 403)") ==
             :rate_limited

    {1, report} =
      with_fixture_env(ctx, ctx.local, "auth_rate_limited", "local-fixture", fn ->
        Doctor.evaluate(doctor_catalog(),
          base_dir: ctx.local,
          default_model: Model.new("claude-live", effort: "medium"),
          default_harness: :claude,
          advertised_url: "https://tightbeam.example",
          hosts: %{"local-fixture" => %{ssh: nil, base_dir: ctx.local, cli_bin: nil}},
          local_host_name: "local-fixture",
          cli_bin: Path.join(ctx.local, "bin"),
          credential_state: fn _provider -> :live end,
          harness_binary_probe: fn harness, _cli_bin ->
            {:ok, %{bin: "/fixture/#{harness}", version: "#{harness} 1.0"}}
          end,
          github_remote_url: @remote
        )
      end)

    assert report.github.state == "rate_limited"
    assert report.github.repair == nil

    for rendered <- [Doctor.format(report, :human), Doctor.format(report, :json)] do
      assert rendered =~ rate_limit_text()
      refute rendered =~ "tightbeam onboard github"
    end

    # A truly invalid token: gh prints the same "is invalid" text, but
    # GitHub answers the repeated request with 401, so the existing path
    # stands even though that 401 carries x-ratelimit-remaining: 0.
    {invalid, 1} =
      run_cli(ctx, ctx.local, "auth_invalid", "local-fixture", ["github-auth-check"],
        input: tool_call("gh pr list --repo example/project")
      )

    assert invalid =~ "failed phase gh auth status; needs_onboarding:"
    assert invalid =~ "is invalid"
    assert invalid =~ "Run: tightbeam onboard github --hostname github.com"
    refute invalid =~ "rate_limited"
    refute invalid =~ "rate limit"

    assert {:error, :needs_onboarding, _detail} =
             with_fixture_env(ctx, ctx.local, "auth_invalid", "local-fixture", fn ->
               GithubAuth.probe(ctx.local, "github.com", @remote)
             end)

    # A 403 carrying GitHub's rate-limit message but not its rate-limit
    # headers is still a rate limit, never a bad sign-in.
    {no_headers, 0} =
      run_cli(ctx, ctx.local, "auth_rate_limited_body", "local-fixture", ["github-auth-check"],
        input: tool_call("gh pr list --repo example/project")
      )

    no_reset =
      "GitHub's API rate limit for this account is used up. " <>
        "GitHub did not say when it resets. The sign-in is fine"

    assert no_headers =~ "rate_limited: " <> no_reset
    refute no_headers =~ "needs_onboarding"
    refute no_headers =~ "onboard github"

    assert {:error, :rate_limited, ^no_reset} =
             with_fixture_env(ctx, ctx.local, "auth_rate_limited_body", "local-fixture", fn ->
               GithubAuth.probe(ctx.local, "github.com", @remote)
             end)
  end

  @tag timeout: 90_000
  test "the hook reuses a good result for five minutes, then probes again and catches a bad token",
       ctx do
    {_stdout, 0} =
      run_cli(ctx, ctx.local, "live", "local-fixture", ["onboard", "github"],
        stderr_to_stdout: false
      )

    File.write!(ctx.log, "")

    # Several gated commands in a row ask GitHub once per hostname and remote.
    for command <- [
          "gh pr list --repo example/project",
          "gh issue list --repo example/project",
          "gh pr view 1 --repo example/project",
          "git push origin HEAD",
          "git fetch origin"
        ] do
      assert {"", 0} =
               run_cli(ctx, ctx.local, "live", "local-fixture", ["github-auth-check"],
                 input: tool_call(command)
               )
    end

    # One probe for the gh calls, one for the origin remote.
    assert auth_status_calls(ctx) == 2
    assert ls_remote_calls(ctx) == 1

    saved = good_result_files(ctx.local)
    assert length(saved) == 2

    for path <- saved do
      assert %{"checked_at_unix" => checked_at} = path |> File.read!() |> JSON.decode!()
      assert map_size(JSON.decode!(File.read!(path))) == 1
      assert_in_delta checked_at, System.os_time(:second), 60
      refute File.read!(path) =~ "fixture-user"
      refute File.read!(path) =~ "example"
      refute File.read!(path) =~ @secret
    end

    # The token goes bad. Within the window the good result still stands...
    assert {"", 0} =
             run_cli(ctx, ctx.local, "auth_invalid", "local-fixture", ["github-auth-check"],
               input: tool_call("gh pr list --repo example/project")
             )

    assert auth_status_calls(ctx) == 2

    # ...and once it has passed, the next command probes and is refused.
    age_good_results!(ctx.local)

    for _attempt <- 1..2 do
      {refusal, 1} =
        run_cli(ctx, ctx.local, "auth_invalid", "local-fixture", ["github-auth-check"],
          input: tool_call("gh pr list --repo example/project")
        )

      assert refusal =~ "failed phase gh auth status; needs_onboarding:"
      assert refusal =~ "Run: tightbeam onboard github --hostname github.com"
    end

    # A bad result is never reused: each refused command asked GitHub.
    assert auth_status_calls(ctx) == 4

    # A rate-limited result is not reused either.
    for _attempt <- 1..2 do
      {notice, 0} =
        run_cli(ctx, ctx.local, "auth_rate_limited", "local-fixture", ["github-auth-check"],
          input: tool_call("gh pr list --repo example/project")
        )

      assert notice =~ "rate_limited: "
    end

    assert auth_status_calls(ctx) == 6

    # A repaired sign-in is seen at once and saved again.
    assert {"", 0} =
             run_cli(ctx, ctx.local, "live", "local-fixture", ["github-auth-check"],
               input: tool_call("gh pr list --repo example/project")
             )

    assert {"", 0} =
             run_cli(ctx, ctx.local, "live", "local-fixture", ["github-auth-check"],
               input: tool_call("gh pr list --repo example/project")
             )

    assert auth_status_calls(ctx) == 7

    # A saved result that cannot be parsed counts as absent.
    for path <- good_result_files(ctx.local), do: File.write!(path, "{not json")

    assert {"", 0} =
             run_cli(ctx, ctx.local, "live", "local-fixture", ["github-auth-check"],
               input: tool_call("gh pr list --repo example/project")
             )

    assert auth_status_calls(ctx) == 8
  end

  @tag timeout: 90_000
  test "a gh without the --active flag still reports the true auth state", ctx do
    # Older packaged gh releases reject `gh auth status --active` as an
    # unknown flag. The probes must not read that as "not signed in".
    install_gh_without_active_flag!(ctx)

    {_stdout, 0} =
      run_cli(ctx, ctx.local, "live", "local-fixture", ["onboard", "github"],
        stderr_to_stdout: false
      )

    {guard_output, 0} =
      run_cli(ctx, ctx.local, "live", "local-fixture", ["github-auth-check"],
        input: tool_call("gh pr list --repo example/project")
      )

    assert guard_output == ""

    assert {:ok, %{account: "fixture-user"}} =
             with_fixture_env(ctx, ctx.local, "live", "local-fixture", fn ->
               GithubAuth.probe(ctx.local, "github.com", @remote)
             end)

    # Let the good result just saved by the hook pass its reuse window.
    age_good_results!(ctx.local)

    {rate_limited, 0} =
      run_cli(ctx, ctx.local, "auth_rate_limited", "local-fixture", ["github-auth-check"],
        input: tool_call("gh pr list --repo example/project")
      )

    assert rate_limited =~ "rate_limited: "
    assert rate_limited =~ rate_limit_text()
    refute rate_limited =~ "unknown flag"

    assert {:error, :rate_limited, _detail} =
             with_fixture_env(ctx, ctx.local, "auth_rate_limited", "local-fixture", fn ->
               GithubAuth.probe(ctx.local, "github.com", @remote)
             end)

    {not_signed_in, 1} =
      run_cli(ctx, ctx.satellite, "live", "satellite-fixture", ["github-auth-check"],
        input: tool_call("gh pr list --repo example/project")
      )

    assert not_signed_in =~ "failed phase gh auth status; needs_onboarding:"
    assert not_signed_in =~ "not logged into any accounts"
    refute not_signed_in =~ "unknown flag"
    refute not_signed_in =~ @secret

    assert {:error, :needs_onboarding, detail} =
             with_fixture_env(ctx, ctx.satellite, "live", "satellite-fixture", fn ->
               GithubAuth.probe(ctx.satellite, "github.com", @remote)
             end)

    assert detail =~ "not logged into any accounts"
    refute detail =~ "unknown flag"

    refute Enum.any?(fixture_calls(ctx), fn {_program, _dir, args} ->
             args =~ "--active"
           end)
  end

  test "timeout is unknown in both probes and never authorizes work", ctx do
    {_stdout, 0} =
      run_cli(ctx, ctx.local, "live", "local-fixture", ["onboard", "github"],
        stderr_to_stdout: false
      )

    File.write!(ctx.log, "")

    {rust_refusal, 1} =
      run_cli(ctx, ctx.local, "timeout", "local-fixture", ["github-auth-check"],
        input: tool_call("gh pr list --repo example/project")
      )

    assert rust_refusal =~ "failed phase gh auth status"
    assert rust_refusal =~ "unknown"
    assert rust_refusal =~ "timed out after 15s"
    refute rust_refusal =~ @secret
    refute Enum.any?(fixture_calls(ctx), fn {program, _dir, _args} -> program == "git" end)

    assert {:error, :unknown, detail} =
             with_fixture_env(ctx, ctx.local, "timeout", "local-fixture", fn ->
               GithubAuth.probe(ctx.local, "github.com", @remote)
             end)

    assert detail =~ "timed out"
    refute detail =~ @secret

    # Task shutdown closes the port at 15s; let the 16s fixture child exit
    # before the suite-wide process leak audit runs.
    Process.sleep(1_500)
  end

  # The fixture gh's rate limit resets 45 minutes after it was asked, less
  # than a minute before this is called.
  defp rate_limit_text do
    clock = fn offset ->
      DateTime.utc_now() |> DateTime.add(offset, :second) |> Calendar.strftime("%H:%M")
    end

    ~r/GitHub's API rate limit for this account is used up\. It resets at (#{clock.(2640)}|#{clock.(2700)}) UTC, in about 45 minutes\. The sign-in is fine/
  end

  defp good_result_files(base_dir) do
    Path.wildcard(
      Path.join([
        base_dir,
        "auth",
        "github",
        "github.com",
        ".tightbeam",
        "good-results",
        "*.json"
      ])
    )
  end

  # Moves every saved good result past the hook's five-minute reuse window.
  defp age_good_results!(base_dir) do
    old = System.os_time(:second) - 301

    for path <- good_result_files(base_dir),
        do: File.write!(path, JSON.encode!(%{"checked_at_unix" => old}))
  end

  defp auth_status_calls(ctx) do
    Enum.count(fixture_calls(ctx), fn {program, _dir, args} ->
      program == "gh" and String.starts_with?(args, "auth status")
    end)
  end

  defp ls_remote_calls(ctx) do
    Enum.count(fixture_calls(ctx), fn {program, _dir, args} ->
      program == "git" and String.starts_with?(args, "ls-remote")
    end)
  end

  defp run_cli(ctx, base_dir, mode, machine, args, opts) do
    env = fixture_env(ctx, base_dir, mode, machine)
    stderr_to_stdout = Keyword.get(opts, :stderr_to_stdout, true)

    case Keyword.fetch(opts, :input) do
      {:ok, input} ->
        input_path =
          Path.join(ctx.root, "tool-call-#{System.unique_integer([:positive])}.json")

        File.write!(input_path, input)

        try do
          System.cmd(
            "/bin/sh",
            [
              "-c",
              ~S(exec "$@" < "$TB_GITHUB_E2E_INPUT"),
              "tightbeam-github-e2e",
              ctx.cli | args
            ],
            env: [{"TB_GITHUB_E2E_INPUT", input_path} | env],
            stderr_to_stdout: stderr_to_stdout
          )
        after
          File.rm!(input_path)
        end

      :error ->
        System.cmd(ctx.cli, args, env: env, stderr_to_stdout: stderr_to_stdout)
    end
  end

  defp with_fixture_env(ctx, base_dir, mode, machine, fun) do
    env = fixture_env(ctx, base_dir, mode, machine)
    previous = Map.new(env, fn {name, _value} -> {name, System.get_env(name)} end)
    Enum.each(env, fn {name, value} -> System.put_env(name, value) end)

    try do
      fun.()
    after
      Enum.each(previous, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)
    end
  end

  defp fixture_env(ctx, base_dir, mode, machine) do
    [
      {"PATH", "#{ctx.bin}:/usr/bin:/bin"},
      {"HOME", ctx.home},
      {"TIGHTBEAM_BASE_DIR", base_dir},
      {"TIGHTBEAM_MACHINE", machine},
      {"GH_CONFIG_DIR", ctx.ambient},
      {"GH_FIXTURE_MODE", mode},
      {"GH_FIXTURE_LOG", ctx.log},
      {"GH_FIXTURE_SECRET", @secret}
    ]
  end

  defp fixture_calls(ctx) do
    ctx.log
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(fn line ->
      [program, config_dir, args] = String.split(line, "|", parts: 3)
      {program, config_dir, args}
    end)
  end

  defp tool_call(command, description \\ nil) do
    tool_input = %{"command" => command}

    tool_input =
      if description, do: Map.put(tool_input, "description", description), else: tool_input

    JSON.encode!(%{"tool_name" => "Bash", "tool_input" => tool_input})
  end

  defp assert_mode(path, expected) do
    assert Bitwise.band(File.stat!(path).mode, 0o777) == expected,
           "expected #{path} mode #{Integer.to_string(expected, 8)}"
  end

  defp ensure_identity!(base_dir) do
    git_dir = Path.join([base_dir, "identity", ".git"])
    File.mkdir_p!(git_dir)
    File.write!(Path.join(git_dir, "HEAD"), "ref: refs/heads/main\n")
    File.write!(Path.join([base_dir, "identity", "README.md"]), "fixture identity\n")
  end

  defp doctor_catalog do
    {:ok,
     %{
       "claude" => [catalog_entry("claude-live", ["medium"])],
       "codex" => [catalog_entry("codex-live", ["high"])],
       "fixture" => [catalog_entry("fixture-model", [])]
     }}
  end

  defp catalog_entry(family, efforts) do
    %{
      family: family,
      context: nil,
      display_name: family,
      name: family,
      efforts: efforts,
      max_input_tokens: nil,
      capabilities: %{},
      provider: :anthropic
    }
  end

  defp write_executable!(path, body) do
    File.write!(path, body)
    File.chmod!(path, 0o755)
  end

  defp gh_fixture do
    ~S"""
    #!/bin/sh
    set -eu
    : "${GH_FIXTURE_LOG:?}"
    : "${GH_CONFIG_DIR:?}"
    mode="${GH_FIXTURE_MODE:-live}"
    secret="${GH_FIXTURE_SECRET:-ghp_fixture_secret}"
    printf 'gh|%s|%s\n' "$GH_CONFIG_DIR" "$*" >> "$GH_FIXTURE_LOG"

    if [ "$mode" = "explode" ]; then
      printf 'fixture gh must not have been called\n' >&2
      exit 99
    fi

    case "$1:$2" in
      auth:status)
        if [ "$mode" = "timeout" ]; then
          sleep 16
        fi
        case "$mode" in
          auth_rate_limited|auth_rate_limited_body|auth_invalid)
            # gh prints the same text for a bad token and a rate-limited 403.
            printf 'github.com\n  X Failed to log in to github.com account fixture-user (%s/hosts.yml)\n  - Active account: true\n  - The token in %s/hosts.yml is invalid.\n' "$GH_CONFIG_DIR" "$GH_CONFIG_DIR"
            exit 1
            ;;
        esac
        if [ -f "$GH_CONFIG_DIR/hosts.yml" ]; then
          exit 0
        fi
        printf 'not logged into any accounts: %s\n' "$secret" >&2
        exit 1
        ;;
      auth:login)
        case " $* " in
          *" --with-token "*)
            printf 'token-stdin login is forbidden\n' >&2
            exit 97
            ;;
        esac
        mkdir -p "$GH_CONFIG_DIR"
        # Deliberately simulate a permissive provider-created file. Tightbeam,
        # not this fixture, must repair it before reporting success.
        umask 022
        printf 'github.com:\n  oauth_token: %s\n  user: fixture-user\n' "$secret" > "$GH_CONFIG_DIR/hosts.yml"
        chmod 644 "$GH_CONFIG_DIR/hosts.yml"
        exit 0
        ;;
      api:--hostname)
        if [ "$4" = "rate_limit" ]; then
          # The probes must not judge a rate limit from this endpoint.
          printf 'unexpected gh fixture invocation: %s\n' "$*" >&2
          exit 98
        fi
        if [ "${5:-}" = "-i" ]; then
          # How real gh -i prints a refused request: status line and headers
          # on stdout, the error on stderr. A rate limit is a 403 with
          # x-ratelimit-remaining 0; a bad token is a 401.
          case "$mode" in
            auth_rate_limited|api_rate_limited)
              reset=$(( $(date +%s) + 2700 ))
              printf 'HTTP/2.0 403 Forbidden\r\nX-Ratelimit-Limit: 5000\r\nX-Ratelimit-Remaining: 0\r\nX-Ratelimit-Reset: %s\r\nX-Ratelimit-Resource: core\r\n\r\n{"message":"API rate limit exceeded for user ID 1."}' "$reset"
              printf 'gh: API rate limit exceeded for user ID 1. (HTTP 403)\n' >&2
              exit 1
              ;;
            auth_rate_limited_body)
              # GitHub's rate-limit message without the rate-limit headers.
              printf 'HTTP/2.0 403 Forbidden\r\nContent-Type: application/json\r\n\r\n{"message":"API rate limit exceeded for user ID 1."}'
              printf 'gh: API rate limit exceeded for user ID 1. (HTTP 403)\n' >&2
              exit 1
              ;;
            auth_invalid)
              printf 'HTTP/2.0 401 Unauthorized\r\nX-Ratelimit-Limit: 5000\r\nX-Ratelimit-Remaining: 0\r\nX-Ratelimit-Reset: 1796759732\r\n\r\n{"message":"Bad credentials"}'
              printf 'gh: Bad credentials (HTTP 401)\n' >&2
              exit 1
              ;;
          esac
        fi
        case "$mode" in
          api_rate_limited)
            printf 'gh: API rate limit exceeded for user ID 1. %s (HTTP 403)\n' "$secret" >&2
            exit 1
            ;;
          api_auth)
            printf 'invalid oauth token %s\n' "$secret" >&2
            exit 1
            ;;
          api_scope)
            printf 'missing required scope %s\n' "$secret" >&2
            exit 1
            ;;
          api_unknown)
            printf 'connection reset by peer %s\n' "$secret" >&2
            exit 1
            ;;
        esac
        printf 'fixture-user\n'
        exit 0
        ;;
      config:get)
        printf 'https\n'
        exit 0
        ;;
      *)
        printf 'unexpected gh fixture invocation: %s\n' "$*" >&2
        exit 98
        ;;
    esac
    """
  end

  # An older gh, which rejects `auth status --active` as an unknown flag, in
  # front of the current fixture for every other call.
  defp install_gh_without_active_flag!(ctx) do
    current = Path.join(ctx.root, "gh-current")
    File.rename!(Path.join(ctx.bin, "gh"), current)

    write_executable!(Path.join(ctx.bin, "gh"), """
    #!/bin/sh
    case " $* " in
      *" --active "*)
        printf 'gh|%s|%s\n' "$GH_CONFIG_DIR" "$*" >> "$GH_FIXTURE_LOG"
        printf 'unknown flag: --active\n\nUsage:  gh auth status [flags]\n' >&2
        exit 1
        ;;
    esac
    exec '#{current}' "$@"
    """)
  end

  defp git_fixture do
    ~S"""
    #!/bin/sh
    set -eu
    : "${GH_FIXTURE_LOG:?}"
    : "${GH_CONFIG_DIR:?}"
    mode="${GH_FIXTURE_MODE:-live}"
    secret="${GH_FIXTURE_SECRET:-ghp_fixture_secret}"
    printf 'git|%s|%s\n' "$GH_CONFIG_DIR" "$*" >> "$GH_FIXTURE_LOG"

    if [ "$*" = "config --get remote.origin.url" ]; then
      printf 'https://github.com/example/project.git\n'
      exit 0
    fi

    case "$*" in
      "config --get-regexp "*|"config --file .gitmodules --get-regexp "*)
        exit 1
        ;;
    esac

    if [ "$mode" = "git_fail" ]; then
      printf 'provider_error=%s refused for %s\n' "$secret" "$2" >&2
      exit 128
    fi

    printf '0123456789abcdef\tHEAD\n'
    """
  end
end
