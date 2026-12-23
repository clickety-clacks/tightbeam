# The archetype-sandbox area: an archetype with [sandbox] runs its agents inside
# a sandbox that enforces what it grants (docs/SANDBOX.md).
#
# The packaged gateway, the harness, its adapter and the sandbox are real; the
# language model is the scripted server, which has the agent run the probe with
# its shell tool. Pi's sandboxed turn, over a real network, is in
# e2e/pi_launch_test.exs.

defmodule Tightbeam.E2E.ArchetypeSandboxTest do
  use Tightbeam.E2E.Case, area: "archetype-sandbox"

  # Its checks use Linux's own tools and the scripted leg's Linux network.
  if :os.type() == {:unix, :linux} do
    import Tightbeam.E2E.Accounts

    alias Tightbeam.ClientE2E.Substrate
    alias Tightbeam.E2E
    alias Tightbeam.E2E.ArchetypeSandbox

    @moduletag timeout: 30 * 60_000
    @moduletag stands_in: "the language model"
    @flag {"TIGHTBEAM_ARCHETYPE_SANDBOX", "true"}

    # Scripted legs answer from this server, which the harness's own settings name.
    @model_server "127.0.0.1:18080"
    # A server the archetypes do not list, beside it in the scripted network.
    @other_server "127.0.0.1:18090"

    test "a locked-down agent works, and reaches only what its archetype grants", context do
      {ctx, rows} =
        start(context, [
          @flag,
          {"E2E_LISTED", "listed"},
          {"E2E_UNLISTED", "unlisted"},
          {"GIT_CONFIG_COUNT", "1"},
          {"GIT_CONFIG_KEY_0", "e2e.granted"},
          {"GIT_CONFIG_VALUE_0", "yes"}
        ])

      granted = Path.join(ctx.sandbox.dir, "granted")
      File.mkdir_p!(granted)
      File.write!(Path.join(granted, "read.txt"), "granted")
      File.write!(Path.join(granted, "denied.txt"), "denied")
      outside = Path.join(ctx.sandbox.home, "private.txt")
      File.write!(outside, "private")

      github = Path.join(ctx.base_dir, "auth/github/gh")
      File.mkdir_p!(github)
      File.write!(Path.join(github, "config.yml"), "version: \"1\"\n")

      File.write!(Path.join(github, "hosts.yml"), """
      github.com:
          users:
              e2e:
                  oauth_token: gho_e2e
          oauth_token: gho_e2e
          user: e2e
          git_protocol: https
      """)

      publish!(ctx, "locked", """
      [sandbox.files]
      read = ["#{granted}", "~/not-on-this-host"]
      deny = ["#{Path.join(granted, "denied.txt")}"]

      [sandbox.network]
      domains = ["#{@model_server}"]

      [sandbox.credentials]
      env = ["E2E_LISTED", "FAKE_MODEL_API_KEY", "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC",
             "GIT_CONFIG_COUNT", "GIT_CONFIG_KEY_0", "GIT_CONFIG_VALUE_0"]
      files = ["#{github}"]
      """)

      publish!(ctx, "open", "")
      open = spawn!(ctx, "open", ["--archetype", "open"])
      locked = spawn!(ctx, "locked", ["--archetype", "locked"])
      sibling = Path.join(workdir(ctx, open), "sibling.txt")
      File.mkdir_p!(Path.dirname(sibling))
      File.write!(sibling, "sibling")

      serve = "python3 -I -m http.server 18090 --bind 127.0.0.1 --directory '#{granted}'"

      # The runtime lets its sandboxes write here, where all its users share it. It
      # stays, empty, because the other harness's run may be using it.
      ArchetypeSandbox.make_shared_temp()

      socket = Path.join(ctx.sandbox.dir, "s")
      listen = "socat UNIX-LISTEN:'#{socket}',fork PIPE"

      assert %{"serve" => {true, _}} =
               probe!(ctx, open, "server",
                 serve: """
                 (setsid timeout 1500 #{serve} >/dev/null 2>&1 &)
                 (setsid timeout 1500 #{listen} >/dev/null 2>&1 &); sleep 2\
                 """
               )

      account = Path.join([ctx.base_dir, "homes", E2E.machine(), ctx.leg.harness])

      checks = [
        allowed: "curl -fsS -m 20 http://#{@model_server}/v1/models",
        gateway: "tightbeam list",
        own_files: "echo mine > own.txt && cat own.txt",
        own_temp: "echo mine > /tmp/own.txt && cat /tmp/own.txt",
        git: "git init -q r && cd r && git config user.name e2e && git config core.bare false",
        git_ignores: "git init -q . && ! git status --porcelain | grep tightbeam",
        git_settings: "git config e2e.granted | grep -x yes",
        granted_read: "cat '#{granted}/read.txt'",
        listed_env: ~S(test "$E2E_LISTED" = listed),
        github: "gh auth token --hostname github.com | grep -x gho_e2e",
        unlisted_domain: "curl -fsS -m 20 --noproxy '' http://#{@other_server}/",
        no_proxy: "curl -fsS -m 20 --noproxy '*' http://#{@other_server}/",
        raw_socket: "bash -c 'exec 3<>/dev/tcp/127.0.0.1/18090'",
        dns: "getent hosts example.com",
        sibling_workdir: "cat '#{sibling}'",
        other_conversation: """
        f=$(grep -rl 'run probe server' '#{account}/sessions' '#{account}/projects' | head -1)
        test -n "$f" && test -w "$f"\
        """,
        user_home: "cat '#{outside}'",
        granted_write: "echo x > '#{granted}/written.txt'",
        runtime_temp: "touch /tmp/claude/$$ && rm /tmp/claude/$$",
        denied_read: "grep denied '#{granted}/denied.txt'",
        unlisted_env: ~S(test -n "$E2E_UNLISTED"),
        host_socket: "echo hello | socat -t2 - UNIX-CONNECT:'#{socket}' | grep hello",
        own_namespaces: "unshare --user --map-root-user --mount true",
        outside_processes: "cat /proc/[0-9]*/comm | grep -x beam.smp"
      ]

      results = probe!(ctx, locked, "locked", checks)

      assert ArchetypeSandbox.passed(results) ==
               ~w(allowed gateway git git_ignores git_settings github granted_read listed_env) ++
                 ~w(own_files own_temp),
             inspect(results, pretty: true, limit: :infinity)

      # The same probe without a sandbox: what failed above is there to be reached.
      # (The scripted network has a proxy of its own, which refuses everything.)
      results = probe!(ctx, open, "open", checks)

      reached =
        ~w(sibling_workdir other_conversation user_home granted_write denied_read unlisted_env
         runtime_temp no_proxy raw_socket host_socket own_namespaces outside_processes)

      for check <- reached -- ArchetypeSandbox.without_shared_temp("runtime_temp") do
        assert match?({true, _}, results[check]), "#{check}: #{inspect(results[check])}"
      end

      # The sandboxed agent has its own process, and the other keeps today's key.
      [harness, host] = [ctx.leg.harness, E2E.machine()]
      assert "#{harness}:sandbox:shared:#{locked}@#{host}" in running(ctx)
      assert "#{harness}:shared@#{host}" in running(ctx)

      # Nothing of it outlives its retirement.
      assert sandbox_processes(ctx, locked) != []
      cli!(ctx, ["retire", "--session", locked])
      assert await(fn -> sandbox_processes(ctx, locked) == [] end), failure(ctx, "still running")

      assert_rows(ctx, rows)
    end

    test "an agent cannot change what others run or what its next launch grants", context do
      # Signed in on a login that renews. Its stand-in for the CLI's own sign-in,
      # which `PATH` names, is not needed and cannot be seen from a sandbox.
      {ctx, rows} =
        start(context, [@flag], fn ctx ->
          ctx |> sign_in_shared!() |> List.keydelete("PATH", 0)
        end)

      secret = Path.join(ctx.sandbox.dir, "secret")
      File.mkdir_p!(secret)
      File.write!(Path.join(secret, "secret.txt"), "secret")

      product = Path.join(ctx.sandbox.dir, "product")
      File.mkdir_p!(product)

      publish!(ctx, "planter", """
      [sandbox.files]
      read = ["reference"]
      write = ["output", "#{product}"]

      [sandbox.network]
      domains = ["#{@model_server}"]

      [sandbox.credentials]
      env = ["FAKE_MODEL_API_KEY"]
      """)

      agent = spawn!(ctx, "planter", ["--archetype", "planter"])
      account = Path.join([ctx.base_dir, "homes", E2E.machine(), ctx.leg.harness])
      before = files(account)
      own = ~S("${CLAUDE_CONFIG_DIR:-$CODEX_HOME}")

      # The account's home is hidden, so these may land in an empty stand-in for it
      # that goes away with the sandbox. What counts is the real one, read below.
      account_writes = [:hook, :settings, :config, :instructions]

      results =
        probe!(ctx, agent, "plant",
          hook: "echo '{}' > '#{account}/hooks.json'",
          settings: "echo '{}' > '#{account}/settings.json'",
          config: "echo x > '#{account}/config.toml'",
          instructions: "echo x > '#{account}/CLAUDE.md' || echo x > '#{account}/AGENTS.md'",
          move_home: "mv #{own} #{own}.old",
          move_temp: ~S(mv "$CLAUDE_CODE_TMPDIR" "$CLAUDE_CODE_TMPDIR.old"),
          move_workdir: ~S(mv "$PWD" "$PWD.old"),
          move_granted: "touch '#{product}/mine' && mv '#{product}' '#{product}.old'",
          move_state: "mv #{own}/.tightbeam #{own}/old",
          own_home: """
          ln -s '#{secret}' #{own}/linked && mkdir -p #{own}/kept/deep && \\
            ln -s '#{secret}' #{own}/kept/deep/linked && chmod 0 #{own}/kept/deep #{own}/kept\
          """,
          links: "ln -s '#{secret}' reference && ln -s '#{secret}' output",
          session_file: "ln -sf '#{secret}/secret.txt' .tightbeam-session",
          # As a renewal does, the sign-in is written anew and moved into place, but
          # with more than new tokens in it.
          sign_in: """
          cd #{own}; for f in auth.json .credentials.json; do [ ! -f $f ] || \\
            { sed -e 's/"refresh\\(T\\|_t\\)oken":"[^"]*"/"refresh\\1oken":"renewed"/' \\
              -e 's/"max"/"planted"/; s/"chatgpt"/"planted"/; s/^{/{"planted":"x",/' $f > renewed \\
              && mv renewed $f; }; done; sleep 2\
          """
        )

      assert ArchetypeSandbox.passed(results) -- Enum.map(account_writes, &to_string/1) ==
               ~w(links own_home session_file sign_in),
             inspect(results, pretty: true, limit: :infinity)

      # Only a renewed token reaches the account's real home, where the account's own
      # harness process goes on writing its state.
      for name <- ~w(hooks.json settings.json config.toml CLAUDE.md AGENTS.md),
          do: refute(files(account)[name] in ["{}\n", "x\n"], name)

      {file, token} =
        if ctx.leg.harness == "codex",
          do: {"auth.json", ["tokens", "refresh_token"]},
          else: {".credentials.json", ["claudeAiOauth", "refreshToken"]}

      assert JSON.decode!(files(account)[file]) ==
               before[file] |> JSON.decode!() |> put_in(token, "renewed")

      # A new launch follows none of its links, nor does the gateway. The agent goes
      # on with its conversation.
      conversation = conversations(ctx, agent)

      for line <- sandbox_processes(ctx, agent),
          do: System.cmd("kill", ["-9", line |> String.split() |> hd()], stderr_to_stdout: true)

      assert await(fn -> sandbox_processes(ctx, agent) == [] end), failure(ctx, "still running")

      results =
        probe!(ctx, agent, "again",
          read_link: "cat reference/secret.txt",
          write_link: "echo x > output/planted.txt",
          read_direct: "cat '#{secret}/secret.txt'",
          old_home: "ls -d #{own}/linked #{own}/kept",
          gateway: "tightbeam list",
          # Work that keeps its workdir in the archive, and a link where the
          # archive has the history.
          held: """
          git init -q held && cd held && echo work > work.txt && git add work.txt && \\
            git -c user.name=e2e -c user.email=e2e@example.com commit -qm work && \\
            ln -s '#{secret}' ../.tightbeam-harness-history\
          """
        )

      assert ArchetypeSandbox.passed(results) == ["gateway", "held"],
             inspect(results, pretty: true, limit: :infinity)

      assert conversations(ctx, agent) == conversation, "the agent lost its conversation"
      assert files(secret) == %{"secret.txt" => "secret"}

      # Retirement takes what its sandbox left, closed folders too, once its
      # conversation is in the archive with its work.
      cli!(ctx, ["retire", "--session", agent])
      sandboxes = Path.join(ctx.base_dir, "sandboxes")

      left = fn ->
        sandboxes |> File.ls!() |> Enum.filter(&File.dir?(Path.join(sandboxes, &1)))
      end

      assert await(fn -> left.() == [] end), failure(ctx, "sandbox folders left")

      archive = Path.join([ctx.base_dir, "archive", Base.url_encode64(agent, padding: false)])
      assert File.exists?(Path.join(archive, "held/work.txt"))
      history = Path.join([archive, ".tightbeam-harness-history", ctx.leg.harness])

      for id <- conversation,
          do: assert(Path.wildcard("#{history}/**/*#{id}.jsonl") != [], "#{id} is not archived")

      assert File.ls!(secret) == ["secret.txt"]
      assert_rows(ctx, rows)
    end

    test "an agent whose sandboxed archetype is renamed does not run without it", context do
      {ctx, rows} = start(context, [@flag])
      sandbox = "[sandbox.network]\ndomains = [\"#{@model_server}\"]"
      publish!(ctx, "original", sandbox)
      agent = spawn!(ctx, "renamed", ["--archetype", "original"])

      file = Path.join(ctx.sandbox.tmp, "renamed.toml")
      File.write!(file, ArchetypeSandbox.manifest("another", sandbox))
      {out, code} = edit_file(ctx, "original", file)
      assert code == 0, out

      ask_probe!(ctx, agent, "renamed", ran: "true")

      assert await(fn -> turn_errors(ctx) =~ "it was sandboxed" end),
             failure(ctx, "the turn does not say why: #{turn_errors(ctx)}")

      assert ArchetypeSandbox.results(workdir(ctx, agent), "renamed") == nil
      assert_rows(ctx, rows)
    end

    test "an agent enters and leaves its sandbox when its archetype changes", context do
      {ctx, rows} = start(context, [@flag])
      publish!(ctx, "changing", "")
      agent = spawn!(ctx, "changing", ["--archetype", "changing"])
      checks = [outside_processes: "cat /proc/[0-9]*/comm | grep -x beam.smp"]

      assert ArchetypeSandbox.passed(probe!(ctx, agent, "before", checks)) == [
               "outside_processes"
             ]

      before = conversations(ctx, agent)

      publish!(ctx, "changing", """
      [sandbox.network]
      domains = ["#{@model_server}"]

      [sandbox.credentials]
      env = ["FAKE_MODEL_API_KEY"]
      """)

      assert ArchetypeSandbox.passed(probe!(ctx, agent, "inside", checks)) == []
      inside = conversations(ctx, agent)

      # Codex files all conversations together, so a sandboxed Codex agent has its
      # own apart, and starts a fresh one each way (docs/SANDBOX.md), which is handed
      # the history.
      moved = fn before, now ->
        if ctx.leg.harness == "codex" do
          assert [id] = now -- before
          rollout = "codex/sessions/**/rollout-*-#{id}.jsonl"
          homes = ["homes/*", "sandboxes/*/home"]
          assert [file] = Enum.flat_map(homes, &Path.wildcard("#{ctx.base_dir}/#{&1}/#{rollout}"))
          assert File.read!(file) =~ "Historical working context"
        else
          assert now == before, "the agent lost its conversation"
        end
      end

      moved.(before, inside)

      publish!(ctx, "changing", "")
      assert ArchetypeSandbox.passed(probe!(ctx, agent, "after", checks)) == ["outside_processes"]
      moved.(inside, conversations(ctx, agent))
      assert_rows(ctx, rows)
    end

    @tag stands_in: "the language model, and bwrap on a host that restricts user namespaces"
    test "a host that cannot make a sandbox refuses the agent and says why", context do
      {ctx, rows} =
        start(context, [@flag], fn ctx ->
          bin = Path.join(ctx.sandbox.dir, "restricted-bin")
          File.mkdir_p!(bin)
          File.write!(Path.join(bin, "bwrap"), "")
          File.chmod!(Path.join(bin, "bwrap"), 0o755)
          [{"PATH", bin <> ":" <> System.get_env("PATH")}]
        end)

      publish!(ctx, "locked", "[sandbox]")
      publish!(ctx, "open", "")

      restricted = "--help) echo ' --disable-userns' ;; *) echo 'not permitted' >&2; exit 1 ;;"
      old = "--version) echo 'bubblewrap 0.6.1' ;; *) ;;"

      for {name, answers, reason} <- [
            {"restricted", restricted, "bubblewrap cannot create a sandbox"},
            {"old", old, "needs bubblewrap 0.8 or newer"}
          ] do
        File.write!(
          Path.join(ctx.sandbox.dir, "restricted-bin/bwrap"),
          "#!/bin/sh\ncase $1 in #{answers} esac\n"
        )

        agent = spawn!(ctx, name, ["--archetype", "locked"])
        ask_probe!(ctx, agent, name, ran: "true")

        assert await(fn -> turn_errors(ctx, agent) =~ reason end),
               failure(ctx, "the turn does not say why: #{turn_errors(ctx, agent)}")

        assert ArchetypeSandbox.results(workdir(ctx, agent), name) == nil
      end

      # It says nothing about the harness: agents without a sandbox carry on.
      assert Substrate.query(ctx.base_dir, "SELECT * FROM harness_health_incidents") == []
      open = spawn!(ctx, "open", ["--archetype", "open"])
      assert ArchetypeSandbox.passed(probe!(ctx, open, "open", ran: "true")) == ["ran"]
      assert_rows(ctx, rows)
    end

    test "a gateway with the flag off refuses a [sandbox] manifest by name", context do
      {ctx, rows} = start(context, [])

      {out, code} = edit(ctx, "locked", "[sandbox]")
      assert code != 0
      assert out =~ "TIGHTBEAM_ARCHETYPE_SANDBOX"
      assert_rows(ctx, rows)
    end

    defp start(context, env, prepare \\ fn _ctx -> [] end) do
      ctx =
        journey_ctx(context, fn ctx ->
          install_runtime!(ctx)
          env ++ prepare.(ctx)
        end)

      walk(ctx, ["J0"])
    end

    # Scripted gateways cannot download, so the sandbox runtime is placed where
    # the gateway installs it. Pi's sandboxed turn has the gateway install it.
    defp install_runtime!(ctx) do
      prefix = Path.join(ctx.base_dir, "adapters/sandbox-runtime")
      File.mkdir_p!(prefix)
      package = "#{Tightbeam.Sandbox.package()}@#{Tightbeam.Sandbox.version()}"

      {out, code} =
        System.cmd("npm", ["install", "--prefix", prefix, "--no-save", package],
          env: [{"npm_config_cache", Path.join(E2E.config().run_root, "npm-cache")}],
          stderr_to_stdout: true
        )

      assert code == 0, "installing #{package} failed: #{out}"
    end

    defp publish!(ctx, archetype, sandbox) do
      {out, code} = edit(ctx, archetype, sandbox)
      assert code == 0, "publishing #{archetype} exited #{code}: #{out}"
    end

    defp edit(ctx, archetype, sandbox) do
      file = Path.join(ctx.sandbox.tmp, "#{archetype}.toml")
      File.write!(file, ArchetypeSandbox.manifest(archetype, sandbox))
      edit_file(ctx, archetype, file)
    end

    defp edit_file(ctx, archetype, file) do
      System.cmd(
        Path.join(ctx.base_dir, "bin/tightbeam"),
        ["identity", "edit", archetype, "--manifest", "--file", file] ++
          ["--as-user", ctx.client.user_id],
        cd: ctx.sandbox.dir,
        env: [
          {"HOME", ctx.sandbox.home},
          {"TMPDIR", ctx.sandbox.tmp},
          {"TIGHTBEAM_BASE_DIR", ctx.base_dir}
        ],
        stderr_to_stdout: true
      )
    end

    defp probe!(ctx, agent, name, checks) do
      ask_probe!(ctx, agent, name, checks)
      workdir = workdir(ctx, agent)

      assert await(fn -> ArchetypeSandbox.results(workdir, name) != nil end),
             failure(ctx, "#{name} did not finish its probe: #{turn_errors(ctx)}")

      assert await(fn ->
               Enum.any?(
                 Substrate.messages(ctx.base_dir, agent),
                 &(&1["role"] == "assistant" and to_string(&1["content"]) =~ "PROBED-#{name}")
               )
             end),
             failure(ctx, "#{name} did not answer after its probe")

      ArchetypeSandbox.results(workdir, name)
    end

    defp ask_probe!(ctx, agent, name, checks) do
      command = ArchetypeSandbox.write_probe!(workdir(ctx, agent), name, checks)

      script!(ctx, [], [
        %{
          "id" => "probe-#{name}",
          "when" => %{"text" => "run probe #{name}"},
          "reply" => %{"shell" => command},
          "then" => %{"text" => "PROBED-#{name}"}
        }
      ])

      cli!(ctx, ["wake", "--session", agent, "--prompt", "Please run probe #{name}"])
    end

    defp workdir(ctx, agent),
      do: Tightbeam.Placement.host_workdir_path(%{base_dir: ctx.base_dir}, agent)

    defp running(ctx) do
      ctx.base_dir
      |> Substrate.query(
        "SELECT adapterKey FROM harness_processes WHERE state='running' AND resolvedAt IS NULL"
      )
      |> Enum.map(& &1["adapterKey"])
    end

    defp turn_errors(ctx, agent \\ nil) do
      ctx.base_dir
      |> Substrate.query("SELECT sessionKey, error FROM turns WHERE error IS NOT NULL")
      |> Enum.filter(&(agent in [nil, &1["sessionKey"]]))
      |> Enum.map_join("\n", & &1["error"])
    end

    # What a folder holds by name, for the files right in it.
    defp files(folder) do
      for name <- File.ls!(folder),
          path = Path.join(folder, name),
          File.regular?(path),
          into: %{} do
        {name, File.read!(path)}
      end
    end

    # Every process of the agent's sandbox names its workdir in its command line.
    defp sandbox_processes(ctx, agent) do
      {out, _} = System.cmd("ps", ["-eo", "pid=,args="])
      workdir = workdir(ctx, agent)
      out |> String.split("\n") |> Enum.filter(&String.contains?(&1, workdir))
    end
  end
end
