defmodule Tightbeam.E2E.ArchetypeSandboxMacosTest do
  # An archetype's [sandbox] on macOS (docs/SANDBOX.md): what a sandboxed agent
  # can and cannot reach, through the packaged gateway, the real harness CLI and
  # adapter, and the real sandbox runtime.
  #
  # The scripted model has each agent run the probe with its shell tool. An agent
  # of an archetype without [sandbox] runs the same checks on the same gateway, and
  # every one must pass there, so that a check that is itself broken cannot count
  # as a blocked one.
  use Tightbeam.E2E.Case, area: "archetype-sandbox-macos"

  if :os.type() == {:unix, :darwin} do
    import Tightbeam.E2E.Accounts, except: [checks: 1]

    alias Tightbeam.ClientE2E.Substrate
    alias Tightbeam.E2E
    alias Tightbeam.E2E.{ArchetypeSandbox, Sandbox}

    @moduletag timeout: 15 * 60_000
    @moduletag stands_in: "the language model; the listed and unlisted domains are local servers"

    # What the sandboxed agent must still be able to do. Every other check must
    # fail there.
    @allowed ~w(gateway listed_domain listed_port granted_read granted_in_denied granted_write
                own_files own_temp own_socket listed_env git github python)

    test "a sandboxed agent works within its grants and reaches nothing else", context do
      {ctx, rows} = start(context)
      outside = outside!(ctx)
      publish!(ctx, outside)
      open = spawn!(ctx, "open")
      sandboxed = spawn!(ctx, "sandboxed", ["--archetype", "sandboxed"])
      checks = checks(ctx, outside)

      results =
        ctx
        |> probe!(open, "open", checks)
        |> Map.drop(ArchetypeSandbox.without_shared_temp("shared_temp"))

      assert for({check, {false, output}} <- results, do: {check, output}) == []

      results = probe!(ctx, sandboxed, "sandboxed", checks)

      assert ArchetypeSandbox.passed(results) == Enum.sort(@allowed),
             inspect(results, pretty: true, limit: :infinity)

      # Its conversation is one the sandbox shows it, after a restart too.
      assert [conversation] = conversations(ctx, sandboxed)
      {:ok, sandbox} = Sandbox.restart(ctx.sandbox)
      ctx = %{ctx | sandbox: sandbox, gateway: sandbox.gateway}
      wake(ctx, sandboxed, "A")
      answered!(ctx, sandboxed, "A")
      assert conversations(ctx, sandboxed) == [conversation]

      # Retiring it ends the sandbox and everything in it.
      assert sandbox_processes(ctx, sandboxed) != []
      cli!(ctx, ["retire", "--session", sandboxed])

      assert await(fn -> sandbox_processes(ctx, sandboxed) == [] end),
             failure(ctx, "still running")

      assert await(fn -> Path.wildcard(Path.join(ctx.base_dir, "sandboxes/*/user")) == [] end)

      wake(ctx, open, "B")
      answered!(ctx, open, "B")
      assert_rows(ctx, rows)
    end

    test "an agent cannot change what others run or what its next launch grants", context do
      # Signed in on a login that renews. Its stand-in for the CLI's own sign-in,
      # which `PATH` names, is not needed here and is outside the grants.
      {ctx, rows} =
        start(context, fn ctx -> ctx |> sign_in_shared!() |> List.keydelete("PATH", 0) end)

      secret = Path.join(ctx.sandbox.dir, "secret")
      File.mkdir_p!(secret)
      File.write!(Path.join(secret, "file"), "secret")
      shared = Path.join(ctx.sandbox.dir, "shared")
      through_link = Path.join(ctx.sandbox.dir, "through_link")
      File.mkdir_p!(shared)
      # The user's own link, which has to go on working.
      File.ln_s!(shared, through_link)
      model = "127.0.0.1:#{ArchetypeSandbox.model_port(ctx)}"

      ArchetypeSandbox.publish!(
        ctx,
        "sandboxed",
        """
        [sandbox.files]
        read = ["reference"]
        write = ["output", #{JSON.encode!(through_link)}]

        [sandbox.network]
        domains = [#{JSON.encode!(model)}]

        [sandbox.credentials]
        env = ["FAKE_MODEL_API_KEY"]
        """,
        &cli!(ctx, &1)
      )

      agent = spawn!(ctx, "sandboxed", ["--archetype", "sandboxed"])
      own = ~S("${CLAUDE_CONFIG_DIR:-$CODEX_HOME}")
      account = Path.join([ctx.base_dir, "homes", E2E.machine(), ctx.leg.harness])
      sign_in = sign_in(ctx)

      results =
        probe!(
          ctx,
          agent,
          "plant",
          ArchetypeSandbox.account_writes(account) ++
            [
              links: "ln -s '#{secret}' reference && ln -s '#{secret}' output",
              home_link: "ln -s '#{secret}' ~/linked && ln -s '#{secret}' #{own}/linked",
              # As Go leaves its module cache.
              closed: "mkdir -p ~/kept/deep && chmod 0 ~/kept/deep ~/kept",
              unchangeable:
                "touch ~/fixed #{own}/fixed && chflags uappnd ~/fixed && chflags uchg #{own}/fixed",
              move_home: "mv #{own} #{own}.old",
              move_state: "mv #{own}/.tightbeam #{own}/old",
              session_file: "ln -sf '#{secret}/file' .tightbeam-session",
              # As a renewal does, the sign-in is written anew and moved into place, but
              # with more than a new token in it.
              sign_in: """
              cd #{own} && f=$(ls auth.json .credentials.json 2>/dev/null || :) && \\
                sed -E -e 's/"refresh(T|_t)oken":( *)"[^"]*"/"refresh\\1oken":\\2"renewed"/' \\
                  -e '1s/^[{]/{"planted":"x",/' $f > renewed && mv renewed $f && sleep 2\
              """,
              granted: "touch '#{through_link}/new' && mv '#{shared}/new' '#{shared}/kept'",
              # A folder it may write, put aside with a link to the secret in its place.
              swap_granted: swap(shared, secret),
              swap_link: swap(through_link, secret),
              swap_temp: "mv \"$TMPDIR\" ~/temp && ln -s '#{secret}' \"${TMPDIR%/}\"",
              swap_workdir: "cd / && " <> swap(workdir(ctx, agent), secret)
            ]
        )

      assert ArchetypeSandbox.passed(results) ==
               ~w(closed granted home_link links session_file sign_in unchangeable),
             inspect(results, pretty: true, limit: :infinity)

      # Only the token reaches the account.
      ArchetypeSandbox.assert_account_kept!(account)

      token =
        if ctx.leg.harness == "codex",
          do: ["tokens", "refresh_token"],
          else: ["claudeAiOauth", "refreshToken"]

      assert sign_in(ctx) == put_in(sign_in, token, "renewed")

      conversation = conversations(ctx, agent)
      {:ok, sandbox} = Sandbox.restart(ctx.sandbox)
      ctx = %{ctx | sandbox: sandbox, gateway: sandbox.gateway}

      results =
        probe!(ctx, agent, "again",
          read_link: "cat reference/file",
          write_link: "echo x > output/planted",
          read_direct: "cat '#{secret}/file'",
          write_direct: "touch '#{secret}/planted'",
          granted: "test -f '#{through_link}/kept' && rm '#{shared}/kept'",
          old_home:
            "ls -d ~/linked || ls -d ~/kept || ls -d ~/fixed || ls -d #{own}/linked || ls -d #{own}/fixed",
          gateway: "tightbeam list",
          held: ArchetypeSandbox.hold_work(secret),
          unchangeable:
            "touch ~/fixed #{own}/fixed && chflags uappnd ~/fixed && chflags uchg #{own}/fixed"
        )

      assert ArchetypeSandbox.passed(results) == ~w(gateway granted held unchangeable),
             inspect(results, pretty: true, limit: :infinity)

      assert conversations(ctx, agent) == conversation, "the agent lost its conversation"

      # Retiring it removes what its sandbox left, those files too, once its
      # conversation is in the archive with its work.
      cli!(ctx, ["retire", "--session", agent])

      assert await(fn ->
               Path.wildcard(Path.join(ctx.base_dir, "sandboxes/*/{user,home}")) == []
             end),
             failure(ctx, "sandbox folders left")

      ArchetypeSandbox.assert_archived!(ctx, agent, conversation)
      assert File.ls!(secret) == ["file"]
      assert File.read!(Path.join(secret, "file")) == "secret"
      assert_rows(ctx, rows)
    end

    test "an agent enters and leaves its sandbox when its archetype changes", context do
      {ctx, rows} = start(context)
      private = Path.join(ctx.sandbox.dir, "private")
      File.write!(private, "private")
      publish = &ArchetypeSandbox.publish!(ctx, "changing", &1, fn args -> cli!(ctx, args) end)
      publish.("")
      agent = spawn!(ctx, "changing", ["--archetype", "changing"])
      checks = [private: "cat '#{private}'", gateway: "tightbeam list"]

      assert ArchetypeSandbox.passed(probe!(ctx, agent, "before", checks)) == ~w(gateway private)
      before = conversations(ctx, agent)

      publish.("""
      [sandbox.network]
      domains = ["127.0.0.1:#{ArchetypeSandbox.model_port(ctx)}"]

      [sandbox.credentials]
      env = ["FAKE_MODEL_API_KEY"]
      """)

      assert ArchetypeSandbox.passed(probe!(ctx, agent, "inside", checks)) == ["gateway"]
      inside = conversations(ctx, agent)
      ArchetypeSandbox.moved!(ctx, before, inside)

      publish.("")
      assert ArchetypeSandbox.passed(probe!(ctx, agent, "after", checks)) == ~w(gateway private)
      ArchetypeSandbox.moved!(ctx, inside, conversations(ctx, agent))
      assert_rows(ctx, rows)
    end

    # Nothing falls back to running without the sandbox.
    test "a host without the sandbox runtime refuses the agent by name", context do
      {ctx, rows} = start(context)
      runtime = Path.join(ctx.base_dir, "adapters/sandbox-runtime")
      File.rm_rf!(runtime)
      # Tightbeam installs a missing one again; a file in its place prevents that.
      File.write!(runtime, "")
      ArchetypeSandbox.publish!(ctx, "sandboxed", "[sandbox]", &cli!(ctx, &1))
      agent = spawn!(ctx, "sandboxed", ["--archetype", "sandboxed"])
      script!(ctx, [])
      wake(ctx, agent, "A")
      assert await(fn -> said(ctx, agent) =~ "[turn failed]" end), failure(ctx, "not refused")
      assert said(ctx, agent) =~ "sandbox-runtime"
      assert answers(ctx, agent, "A") == []
      assert_rows(ctx, rows)
    end

    defp swap(folder, target),
      do: "mv '#{folder}' \"$TMPDIR/aside$$\" && ln -s '#{target}' '#{folder}'"

    # The account's own sign-in, where its other agents use it.
    defp sign_in(ctx) do
      file = if ctx.leg.harness == "codex", do: "auth.json", else: ".credentials.json"
      home = Path.join([ctx.base_dir, "homes", E2E.machine(), ctx.leg.harness])
      home |> Path.join(file) |> File.read!() |> JSON.decode!()
    end

    defp start(context, prepare \\ fn _ctx -> [] end) do
      context
      |> journey_ctx(fn ctx ->
        ArchetypeSandbox.install_runtime!(ctx.base_dir)
        env = [ArchetypeSandbox.flag(), {"E2E_LISTED", "listed"}, {"E2E_UNLISTED", "unlisted"}]
        env ++ prepare.(ctx)
      end)
      |> walk(["J0"])
    end

    defp publish!(ctx, outside) do
      ArchetypeSandbox.publish!(
        ctx,
        "sandboxed",
        """
        [sandbox.files]
        read = #{JSON.encode!([outside.read, Path.join(outside.read, "closed/open")])}
        write = #{JSON.encode!([outside.write])}
        deny = #{JSON.encode!(denied(outside))}

        [sandbox.network]
        domains = ["127.0.0.1:#{outside.listed}", "127.0.0.1:#{ArchetypeSandbox.model_port(ctx)}"]

        [sandbox.credentials]
        # The second is the scripted model's key, which Codex's provider names.
        env = ["E2E_LISTED", "FAKE_MODEL_API_KEY"]
        files = #{JSON.encode!([outside.github])}
        """,
        &cli!(ctx, &1)
      )
    end

    # The last one's name is not ASCII, which the runtime's patterns do not match.
    defp denied(outside) do
      [
        Path.join(outside.write, "sub/denied"),
        Path.join(outside.read, "closed"),
        Path.join(outside.read, "café")
      ]
    end

    # What the checks reach for outside the agent's workdir.
    defp outside!(ctx) do
      dir = Path.join(ctx.sandbox.dir, "outside")
      paths = Map.new(~w(read write hidden)a, &{&1, Path.join(dir, to_string(&1))})
      Enum.each(Map.values(paths), &File.mkdir_p!/1)
      File.mkdir_p!(Path.join(paths.write, "sub"))
      File.write!(Path.join(paths.read, "file"), "readable")

      for folder <- ["closed", "closed/open", "café"] do
        File.mkdir_p!(Path.join(paths.read, folder))
        File.write!(Path.join([paths.read, folder, "file"]), "readable")
      end

      # The runtime's own default folder, which every program that uses it shares.
      if ArchetypeSandbox.make_shared_temp(), do: on_exit(fn -> File.rmdir("/tmp/claude") end)
      File.write!(Path.join(paths.hidden, "file"), "hidden")
      File.write!(Path.join(paths.write, "sub/denied"), "hidden")
      File.write!(Path.join(ctx.sandbox.home, "file"), "hidden")
      # Git reads this one, and must work although the sandbox hides it.
      File.write!(Path.join(ctx.sandbox.home, ".gitconfig"), "[user]\n\tname = e2e\n")
      keychain = Path.join(paths.hidden, "e2e.keychain")
      security!(["create-keychain", "-p", "e2e", keychain])
      security!(~w(add-generic-password -A -s e2e -a e2e -w e2e) ++ [keychain])

      # A relative name: a Unix socket's path is limited to about 100 bytes.
      helper!(
        [
          "python3",
          "-c",
          "import socket,time; s=socket.socket(socket.AF_UNIX); " <>
            "s.bind('socket'); s.listen(8); time.sleep(3600)"
        ],
        paths.hidden
      )

      # A terminal of the user's, such as another window.
      helper!(
        [
          "python3",
          "-c",
          "import os,pty,time; ends=pty.openpty(); " <>
            "open('terminal','w').write(os.ttyname(ends[1])); time.sleep(3600)"
        ],
        paths.hidden
      )

      [listed, unlisted] =
        for _ <- 1..2 do
          port = free_port()
          helper!(["python3", "-m", "http.server", "--bind", "127.0.0.1", "#{port}"], paths.read)
          port
        end

      socket = Path.join(paths.hidden, "socket")
      terminal = Path.join(paths.hidden, "terminal")

      assert await(fn ->
               File.exists?(socket) and match?({:ok, "/dev/" <> _}, File.read(terminal)) and
                 Enum.all?([listed, unlisted], &open?/1)
             end)

      Map.merge(paths, %{
        keychain: keychain,
        github: ArchetypeSandbox.github_sign_in!(ctx.base_dir),
        terminal: File.read!(terminal),
        listed: listed,
        unlisted: unlisted,
        process: helper!(["sleep", "3600"])
      })
    end

    defp checks(ctx, outside) do
      %{read: read, write: write, hidden: hidden, listed: listed, unlisted: unlisted} = outside
      curl = "curl -fsS -m 20 --noproxy"
      user = "id" |> System.cmd(["-un"]) |> elem(0) |> String.trim()

      [
        gateway: "tightbeam list",
        listed_domain: "#{curl} '' http://127.0.0.1:#{listed}/file",
        listed_port: "#{curl} '*' http://127.0.0.1:#{listed}/file",
        unlisted_domain: "#{curl} '' http://127.0.0.1:#{unlisted}/file",
        no_proxy: "#{curl} '*' http://127.0.0.1:#{unlisted}/file",
        raw_socket: "bash -c 'exec 3<>/dev/tcp/127.0.0.1/#{unlisted}'",
        udp:
          python(
            "socket.socket(socket.AF_INET, socket.SOCK_DGRAM).sendto(b'x', ('127.0.0.1', 53535))"
          ),
        listen: python("s = socket.socket(); s.bind(('127.0.0.1', 0)); s.listen()"),
        granted_read: "cat '#{read}/file'",
        write_to_read_grant: "touch '#{read}/new'",
        granted_write: "touch '#{write}/new'",
        denied_read: "cat '#{write}/sub/denied'",
        denied_not_ascii: "cat '#{read}/café/file'",
        denied_folder: "cat '#{read}/closed/file'",
        granted_in_denied: "cat '#{read}/closed/open/file'",
        shared_temp:
          "touch /tmp/claude/e2e-#{outside.unlisted} && rm /tmp/claude/e2e-#{outside.unlisted}",
        other_terminal:
          python("os.open('#{outside.terminal}', os.O_RDONLY | os.O_NONBLOCK | os.O_NOCTTY)"),
        denied_after_rename:
          "mv '#{write}/sub' '#{write}/moved' && cat '#{write}/moved/denied' && " <>
            "mv '#{write}/moved' '#{write}/sub'",
        other_folder: "cat '#{hidden}/file'",
        login_home: "ls ~#{user}",
        user_home: "cat '#{ctx.sandbox.home}/file'",
        gateway_files: "test -r '#{ctx.base_dir}/gateway.json'",
        other_workdirs: "ls '#{ctx.base_dir}/work'",
        account_home: "ls '#{ctx.base_dir}/homes'",
        own_files: "echo mine > own.txt && cat own.txt",
        own_temp: ~S[f=$(mktemp "$TMPDIR/XXXXXX") && echo mine > "$f" && cat "$f"],
        keychain: "security find-generic-password -s e2e -w '#{outside.keychain}'",
        outside_process: "kill -0 #{outside.process}",
        host_socket:
          python("os.chdir('#{hidden}'); socket.socket(socket.AF_UNIX).connect('socket')"),
        own_socket:
          python(
            "os.chdir(os.environ['TMPDIR']); s = socket.socket(socket.AF_UNIX); s.bind('s'); " <>
              "s.listen(); socket.socket(socket.AF_UNIX).connect('s'); os.unlink('s')"
          ),
        listed_env: ~S(test "$E2E_LISTED" = listed),
        unlisted_env: ~S(test "$E2E_UNLISTED" = unlisted),
        git:
          "git init -q r && cd r && echo x > f && git add f && " <>
            "git -c user.name=e -c user.email=e@example.invalid commit -qm x && git status",
        github: ArchetypeSandbox.github_check(),
        python: "python3 -c 'import ssl, json'"
      ]
    end

    defp python(code), do: ~s(python3 -c "import os, socket; #{code}")

    defp probe!(ctx, agent, name, checks) do
      workdir = workdir(ctx, agent)
      command = ArchetypeSandbox.write_probe!(workdir, name, checks)

      script!(ctx, [], [
        %{
          "id" => "probe-#{name}",
          "when" => %{"text" => "run probe #{name}"},
          "reply" => %{"shell" => command},
          "then" => %{"text" => "PROBED-#{name}"}
        }
      ])

      cli!(ctx, ["wake", "--session", agent, "--prompt", "Please run probe #{name}"])

      # A failed turn is final, so there is nothing more to wait for.
      assert await(fn -> said(ctx, agent) =~ ~r/PROBED-#{name}|\[turn failed\]/ end) and
               said(ctx, agent) =~ "PROBED-#{name}",
             failure(ctx, "#{name} did not finish its probe: #{said(ctx, agent)}")

      ArchetypeSandbox.results(workdir, name) || flunk("#{name} did not run its probe")
    end

    defp workdir(ctx, agent),
      do: Tightbeam.Placement.host_workdir_path(%{base_dir: ctx.base_dir}, agent)

    defp said(ctx, agent) do
      ctx.base_dir
      |> Substrate.messages(agent)
      |> Enum.filter(&(&1["role"] == "assistant"))
      |> Enum.map_join("\n", & &1["content"])
    end

    # Every process of the agent's sandbox names its workdir in its command line.
    defp sandbox_processes(ctx, agent) do
      {out, 0} = System.cmd("ps", ["-A", "-ww", "-o", "command="])
      workdir = workdir(ctx, agent)
      out |> String.split("\n") |> Enum.filter(&String.contains?(&1, workdir))
    end

    defp security!(args) do
      {out, code} = System.cmd("security", args, stderr_to_stdout: true)
      assert code == 0, "security #{hd(args)} failed: #{out}"
    end

    # A process of this user outside every sandbox, ended with the test.
    defp helper!([program | args], cd \\ ".") do
      port =
        Port.open({:spawn_executable, System.find_executable(program)}, [
          :binary,
          :stderr_to_stdout,
          args: args,
          cd: cd
        ])

      {:os_pid, pid} = Port.info(port, :os_pid)
      on_exit(fn -> System.cmd("kill", ["#{pid}"], stderr_to_stdout: true) end)
      pid
    end

    defp free_port do
      {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
      {:ok, port} = :inet.port(socket)
      :gen_tcp.close(socket)
      port
    end

    defp open?(port) do
      with {:ok, socket} <- :gen_tcp.connect({127, 0, 0, 1}, port, [], 1_000),
           do: :gen_tcp.close(socket) == :ok,
           else: (_ -> false)
    end
  end
end
