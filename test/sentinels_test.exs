defmodule Tightbeam.SentinelsTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{DB, Gateway, Identity, Ledger, Model, Org, Placement, Projection, Schema}
  alias Tightbeam.{SentinelSupervisor, Sentinels}
  alias Tightbeam.Wakes

  # Two synthetic bundles that each declare a sentinel named "watch", so a bare
  # name is ambiguous and each qualified name is distinct.
  @bundles ~w(alpha-bundle beta-bundle)

  setup do
    # The seed commit trips git's auto-maintenance, which detaches and repacks the
    # identity repository in the background. A later write that races its cleanup of
    # an object directory fails on macOS as "unable to create temporary file: Invalid
    # argument", and a repack still running at on_exit breaks File.rm_rf!/1. Nothing
    # here tests maintenance, so this module's git never starts it.
    disable_git_auto_maintenance!()

    root = Path.join(System.tmp_dir!(), "tb-sentinels-#{System.unique_integer([:positive])}")
    bundles = Path.join(root, "kungfu")
    base = Path.join(root, "runtime")
    Enum.each(@bundles, &write_bundle!(bundles, &1))

    previous = Application.get_env(:tightbeam, :kungfu_bundle_root_dir)
    Application.put_env(:tightbeam, :kungfu_bundle_root_dir, bundles)

    db = :"sentinels_db_#{System.unique_integer([:positive])}"
    start_supervised!({DB, path: ":memory:", name: db})
    :ok = Schema.ensure_all(db)
    :ok = DB.execute(db, "INSERT INTO users(userId,isAdmin,createdAt) VALUES ('carla',1,1)")

    on_exit(fn ->
      if previous,
        do: Application.put_env(:tightbeam, :kungfu_bundle_root_dir, previous),
        else: Application.delete_env(:tightbeam, :kungfu_bundle_root_dir)

      File.rm_rf!(root)
    end)

    %{root: root, bundles: bundles, base: base, db: db, host: Placement.local_host_name()}
  end

  describe "manifest declarations" do
    test "each malformed sentinel declaration is refused by name", ctx do
      cases = [
        {~s(name = "watch"\ncommand = "sentinels/watch"\nrequires = []\nextra = 1),
         ~r/unknown keys extra/},
        {~s(name = "../watch"\ncommand = "sentinels/watch"\nrequires = []),
         ~r/sentinel name must match/},
        {~s(name = "watch"\ncommand = "../outside"\nrequires = []),
         ~r/command must be a file path inside the bundle/},
        {~s(name = "watch"\ncommand = "manifest.toml"\nrequires = []),
         ~r/command must be a file path inside the bundle/},
        {~s(name = "watch"\ncommand = "sentinels/watch"\nrequires = ["lower"]),
         ~r/requires must be a list of names/},
        {~s(name = "watch"\ncommand = "sentinels/absent"\nrequires = []),
         ~r/command sentinels\/absent, which the bundle does not ship/}
      ]

      for {declaration, message} <- cases do
        write_manifest!(ctx.bundles, "alpha-bundle", "[[sentinels]]\n#{declaration}\n")
        assert_raise ArgumentError, message, fn -> learn!(ctx.base, "alpha-bundle") end
      end

      duplicate = """
      [[sentinels]]
      name = "watch"
      command = "sentinels/watch"
      requires = []

      [[sentinels]]
      name = "watch"
      command = "sentinels/watch"
      requires = []
      """

      write_manifest!(ctx.bundles, "alpha-bundle", duplicate)

      assert_raise ArgumentError, ~r/declares sentinel watch twice/, fn ->
        learn!(ctx.base, "alpha-bundle")
      end
    end

    test "learned commands are executable, bundle-namespaced and distinct", ctx do
      learn_both!(ctx)
      dir = Path.join(ctx.base, "identity")

      for bundle <- @bundles do
        path = "kungfu/#{bundle}/sentinels/watch"
        {tree, 0} = System.cmd("git", ["-C", dir, "ls-tree", "tightbeam/live", "--", path])
        assert tree =~ ~r/^100755 blob /
      end

      assert %{sentinels: sentinels} = Identity.learned_sentinels(ctx.base)

      assert Enum.sort(Enum.map(sentinels, &{&1.qualified, &1.command_path})) == [
               {"alpha-bundle/watch", "kungfu/alpha-bundle/sentinels/watch"},
               {"beta-bundle/watch", "kungfu/beta-bundle/sentinels/watch"}
             ]
    end
  end

  describe "names" do
    test "a bare name shared by two bundles is ambiguous; qualified names resolve", ctx do
      learn_both!(ctx)

      assert {:error, %{code: "ambiguous_sentinel", message: message}} =
               Sentinels.resolve(ctx.base, "watch")

      assert message =~ "alpha-bundle/watch"
      assert message =~ "beta-bundle/watch"

      assert {:ok, %{qualified: "beta-bundle/watch", requires: ["WATCH_TARGET", "WATCH_EXTRA"]}} =
               Sentinels.resolve(ctx.base, "beta-bundle/watch")

      assert {:error, %{code: "unknown_sentinel"}} =
               Sentinels.resolve(ctx.base, "alpha-bundle/other")
    end

    test "a bare name declared by one bundle resolves", ctx do
      Identity.init!(ctx.base)
      learn!(ctx.base, "alpha-bundle")
      assert {:ok, %{qualified: "alpha-bundle/watch"}} = Sentinels.resolve(ctx.base, "watch")
    end
  end

  describe "setup computation" do
    test "learning starts nothing and reports what remains until the list is empty", ctx do
      learn_both!(ctx)

      assert Sentinels.states(ctx.db, ctx.host) == %{}
      refute File.exists?(Path.join(ctx.base, "sentinels"))

      setup = Sentinels.setup(ctx.base, ctx.db, ctx.host, "alpha-bundle")
      assert setup.setup_text == "Synthetic setup for alpha-bundle.\n"
      assert setup.sentinels == ["alpha-bundle/watch"]

      assert Enum.map(setup.pending, &{&1.state, &1[:setting]}) == [
               {"setting-missing", "WATCH_TARGET"},
               {"setting-missing", "WATCH_EXTRA"},
               {"disabled", nil}
             ]

      assert hd(setup.pending).action ==
               "run: tightbeam host-env-set --sentinel alpha-bundle/watch WATCH_TARGET=<value>"

      {:ok, sentinel} = Sentinels.resolve(ctx.base, "alpha-bundle/watch")

      assert {:error,
              %{
                code: "sentinel_settings_missing",
                missing: ["WATCH_TARGET", "WATCH_EXTRA"],
                message: message
              }} =
               Sentinels.enable(ctx.db, ctx.host, sentinel, "user:carla")

      assert message =~
               "set each with: tightbeam host-env-set --sentinel alpha-bundle/watch WATCH_TARGET=<value>; " <>
                 "tightbeam host-env-set --sentinel alpha-bundle/watch WATCH_EXTRA=<value>"

      set_settings!(ctx, "alpha-bundle/watch", %{"WATCH_TARGET" => "a", "WATCH_EXTRA" => "b"})

      assert [%{state: "disabled"}] =
               Sentinels.setup(ctx.base, ctx.db, ctx.host, "alpha-bundle").pending

      assert {:ok, %{state: "enabled"}} =
               Sentinels.enable(ctx.db, ctx.host, sentinel, "user:carla")

      assert Sentinels.setup(ctx.base, ctx.db, ctx.host, "alpha-bundle").pending == []

      assert ["beta-bundle"] ==
               ctx.base
               |> Sentinels.setup_all(ctx.db, ctx.host)
               |> Enum.reject(&(&1.pending == []))
               |> Enum.map(& &1.bundle)
    end

    test "kungfu-setup and sentinel-list report names and states, never values", ctx do
      learn_both!(ctx)
      set_settings!(ctx, "alpha-bundle/watch", %{"WATCH_TARGET" => "synthetic-secret-value"})
      handlers = Gateway.handlers(%{db: ctx.db, base_dir: ctx.base})

      setup = handlers["kungfu-setup"].(%{origin: "process:any", params: %{name: "alpha-bundle"}})
      assert setup.bundle == "alpha-bundle"
      assert Enum.map(setup.pending, & &1.state) == ["setting-missing", "disabled"]

      listed = handlers["sentinel-list"].(%{origin: "process:any", params: %{}})

      assert [
               %{sentinel: "alpha-bundle/watch", state: "disabled", missing: ["WATCH_EXTRA"]},
               _beta
             ] =
               listed.sentinels

      refute inspect(setup) =~ "synthetic-secret-value"
      refute inspect(listed) =~ "synthetic-secret-value"
    end

    test "relearn reports installed bundle setup while learn keeps its existing result", ctx do
      Identity.init!(ctx.base)
      handlers = Gateway.handlers(%{db: ctx.db, base_dir: ctx.base})

      learned =
        handlers["learn"].(%{
          verb: "learn",
          origin: "user:carla",
          params: %{name: "alpha-bundle"},
          invocation_id: "learn-before-relearn-setup"
        })

      assert %{
               state: "published",
               kungfu: "alpha-bundle",
               setup: %{bundle: "alpha-bundle", pending: learn_pending}
             } = learned

      assert Enum.map(learn_pending, & &1.state) == [
               "setting-missing",
               "setting-missing",
               "disabled"
             ]

      add_monitor_sentinel!(ctx, "alpha-bundle")

      relearned =
        handlers["identity-relearn"].(%{
          verb: "identity-relearn",
          origin: "user:carla",
          params: %{},
          invocation_id: "relearn-installed-setup"
        })

      assert %{state: "published", setup: [%{bundle: "alpha-bundle", pending: pending}]} =
               relearned

      assert Enum.any?(pending, fn item ->
               item.sentinel == "alpha-bundle/monitor" and item.state == "setting-missing" and
                 item.setting == "MONITOR_TARGET"
             end)

      set_settings!(ctx, "alpha-bundle/watch", %{
        "WATCH_TARGET" => "watch-target",
        "WATCH_EXTRA" => "watch-extra"
      })

      set_settings!(ctx, "alpha-bundle/monitor", %{"MONITOR_TARGET" => "monitor-target"})
      enable!(ctx, "alpha-bundle/watch")
      enable!(ctx, "alpha-bundle/monitor")
      File.write!(Path.join([ctx.bundles, "alpha-bundle", "setup.md"]), "Updated setup.\n")

      configured =
        handlers["identity-relearn"].(%{
          verb: "identity-relearn",
          origin: "user:carla",
          params: %{},
          invocation_id: "relearn-no-pending-setup"
        })

      assert %{state: "published", setup: [%{bundle: "alpha-bundle", pending: []}]} = configured
    end

    test "successful relearn resolve reports setup and unresolved conflicts remain explicit",
         ctx do
      Identity.init!(ctx.base)
      handlers = Gateway.handlers(%{db: ctx.db, base_dir: ctx.base})
      role_guidance = "guidance/alpha-bundle-role.md"

      assert %{state: "published"} =
               handlers["learn"].(%{
                 verb: "learn",
                 origin: "user:carla",
                 params: %{name: "alpha-bundle"},
                 invocation_id: "learn-before-relearn-resolve"
               })

      candidate =
        Identity.edit!(
          ctx.base,
          "alpha-bundle.alpha-bundle-role",
          :guidance,
          "Organization's local guidance.\n",
          "user:carla"
        )

      assert {:ok, _revision} = Identity.publish_live!(ctx.base, candidate)

      File.write!(
        Path.join([ctx.bundles, "alpha-bundle", role_guidance]),
        "Installed guidance.\n"
      )

      add_monitor_sentinel!(ctx, "alpha-bundle")

      conflicted =
        handlers["identity-relearn"].(%{
          verb: "identity-relearn",
          origin: "user:carla",
          params: %{},
          invocation_id: "relearn-unresolved-conflict"
        })

      assert %{state: "relearn-conflicted", conflicting_paths: [^role_guidance]} = conflicted
      refute Map.has_key?(conflicted, :setup)

      identity_dir = Path.join(ctx.base, "identity")
      File.write!(Path.join(identity_dir, role_guidance), "Organization's local guidance.\n")
      {_, 0} = System.cmd("git", ["add", "--", role_guidance], cd: identity_dir)

      resolved =
        handlers["identity-relearn"].(%{
          verb: "identity-relearn",
          origin: "user:carla",
          params: %{action: "resolve"},
          invocation_id: "relearn-resolve-setup"
        })

      assert %{state: "published", setup: [%{bundle: "alpha-bundle", pending: pending}]} =
               resolved

      assert Enum.any?(pending, &(&1.sentinel == "alpha-bundle/monitor"))
    end
  end

  describe "sentinel settings" do
    test "sentinel scope stays out of harness environments and results carry names only", ctx do
      learn_both!(ctx)
      handlers = Gateway.handlers(%{db: ctx.db, base_dir: ctx.base})

      set =
        handlers["host-env-set"].(%{
          origin: "user:carla",
          params: %{
            sentinel: "alpha-bundle/watch",
            name: "WATCH_TARGET",
            value: "synthetic-secret-value"
          }
        })

      assert %{sentinel: "alpha-bundle/watch", name: "WATCH_TARGET", changed: true} = set

      reserved_name_set =
        handlers["host-env-set"].(%{
          origin: "user:carla",
          params: %{
            sentinel: "alpha-bundle/watch",
            name: "CODEX_HOME",
            value: "synthetic-codex-home"
          }
        })

      assert %{sentinel: "alpha-bundle/watch", name: "CODEX_HOME", changed: true} =
               reserved_name_set

      assert %{code: "invalid_env_name"} =
               handlers["host-env-set"].(%{
                 origin: "user:carla",
                 params: %{
                   sentinel: "alpha-bundle/watch",
                   name: "CODEX-HOME",
                   value: "synthetic-codex-home"
                 }
               })

      listed =
        handlers["host-env-list"].(%{
          origin: "user:carla",
          params: %{sentinel: "alpha-bundle/watch"}
        })

      assert Enum.sort(Enum.map(listed.settings, & &1.name)) == ["CODEX_HOME", "WATCH_TARGET"]
      assert listed.missing == ["WATCH_EXTRA"]
      refute inspect({set, reserved_name_set, listed}) =~ "synthetic-secret-value"
      refute inspect({set, reserved_name_set, listed}) =~ "synthetic-codex-home"

      assert %{overlays: []} = handlers["host-env-list"].(%{origin: "user:carla", params: %{}})

      {:ok, [[projected]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM host_environment_projection")
      assert projected == 0

      assert %{code: "sentinel_scope_conflict"} =
               handlers["host-env-set"].(%{
                 origin: "user:carla",
                 params: %{
                   sentinel: "alpha-bundle/watch",
                   harness: "claude",
                   name: "WATCH_TARGET",
                   value: "x"
                 }
               })

      assert %{code: "reserved_env_name"} =
               handlers["host-env-set"].(%{
                 origin: "user:carla",
                 params: %{
                   host: ctx.host,
                   harness: "claude",
                   name: "CODEX_HOME",
                   value: "synthetic-codex-home"
                 }
               })

      assert %{code: "sentinel_host_not_local"} =
               handlers["host-env-set"].(%{
                 origin: "user:carla",
                 params: %{
                   sentinel: "alpha-bundle/watch",
                   host: "elsewhere",
                   name: "WATCH_TARGET",
                   value: "x"
                 }
               })

      assert %{code: "ambiguous_sentinel"} =
               handlers["host-env-set"].(%{
                 origin: "user:carla",
                 params: %{sentinel: "watch", name: "WATCH_TARGET", value: "x"}
               })

      assert %{removed: true} =
               handlers["host-env-unset"].(%{
                 origin: "user:carla",
                 params: %{sentinel: "alpha-bundle/watch", name: "WATCH_TARGET"}
               })
    end

    test "shipped landing watcher can be configured and enabled from setup.md", ctx do
      bundle_root = Path.expand("support/fixtures/kungfu", __DIR__)
      shipped_bundle = Path.join(bundle_root, "agentic-engineering")
      previous_bundle_root = Application.get_env(:tightbeam, :kungfu_bundle_root_dir)
      previous_identity_source = Application.get_env(:tightbeam, :identity_source_dir)

      Application.put_env(:tightbeam, :kungfu_bundle_root_dir, bundle_root)
      Application.put_env(:tightbeam, :identity_source_dir, shipped_bundle)

      try do
        Identity.init!(ctx.base)
        {:ok, candidate} = Identity.learn!(ctx.base, "agentic-engineering", "user:carla")
        {:ok, _revision} = Identity.publish_live!(ctx.base, candidate)

        qualified = "agentic-engineering/landing-watch"
        host = ctx.host
        shipped_setup = Sentinels.setup(ctx.base, ctx.db, ctx.host, "agentic-engineering")

        for instruction <- [
              "tightbeam host-env-set --sentinel #{qualified} GH_CONFIG_DIR=<dir>",
              "tightbeam host-env-set --sentinel #{qualified} LANDING_REPOS=",
              "tightbeam sentinel enable #{qualified}"
            ] do
          assert shipped_setup.setup_text =~ instruction
        end

        gh_config_dir = Path.join(ctx.root, "synthetic-gh-config")
        File.mkdir_p!(gh_config_dir)
        handlers = Gateway.handlers(%{db: ctx.db, base_dir: ctx.base})

        assert %{
                 sentinel: ^qualified,
                 host: ^host,
                 name: "GH_CONFIG_DIR",
                 changed: true
               } =
                 handlers["host-env-set"].(%{
                   origin: "user:carla",
                   params: %{
                     sentinel: qualified,
                     name: "GH_CONFIG_DIR",
                     value: gh_config_dir
                   }
                 })

        assert %{
                 sentinel: ^qualified,
                 host: ^host,
                 name: "LANDING_REPOS",
                 changed: true
               } =
                 handlers["host-env-set"].(%{
                   origin: "user:carla",
                   params: %{
                     sentinel: qualified,
                     name: "LANDING_REPOS",
                     value: "example/repo@main=pdo:example"
                   }
                 })

        assert Enum.map(shipped_setup.pending, & &1.state) == [
                 "setting-missing",
                 "disabled"
               ]

        configured =
          handlers["kungfu-setup"].(%{
            origin: "user:carla",
            params: %{name: "agentic-engineering"}
          })

        assert Enum.map(configured.pending, & &1.state) == ["disabled"]

        # Exercise the shipped enable handler without starting the watcher or
        # making GitHub/Tightbeam provider calls in this isolated fixture.
        refute Process.whereis(SentinelSupervisor)

        assert %{sentinel: ^qualified, host: ^host, state: "enabled"} =
                 handlers["sentinel-enable"].(%{
                   origin: "user:carla",
                   params: %{name: qualified}
                 })

        assert Sentinels.setup(ctx.base, ctx.db, ctx.host, "agentic-engineering").pending == []

        assert %{code: "reserved_env_name"} =
                 handlers["host-env-set"].(%{
                   origin: "user:carla",
                   params: %{
                     host: ctx.host,
                     harness: "claude",
                     name: "GH_CONFIG_DIR",
                     value: gh_config_dir
                   }
                 })
      after
        if is_nil(previous_bundle_root),
          do: Application.delete_env(:tightbeam, :kungfu_bundle_root_dir),
          else: Application.put_env(:tightbeam, :kungfu_bundle_root_dir, previous_bundle_root)

        if is_nil(previous_identity_source),
          do: Application.delete_env(:tightbeam, :identity_source_dir),
          else: Application.put_env(:tightbeam, :identity_source_dir, previous_identity_source)
      end
    end

    test "removing a bundle forgets its states and settings and leaves the other's", ctx do
      learn_both!(ctx)
      set_settings!(ctx, "alpha-bundle/watch", %{"WATCH_TARGET" => "a", "WATCH_EXTRA" => "b"})
      set_settings!(ctx, "beta-bundle/watch", %{"WATCH_TARGET" => "c", "WATCH_EXTRA" => "d"})
      enable!(ctx, "alpha-bundle/watch")
      enable!(ctx, "beta-bundle/watch")

      assert :ok = Sentinels.remove_bundle(ctx.db, ctx.host, "alpha-bundle")

      assert Map.keys(Sentinels.states(ctx.db, ctx.host)) == ["beta-bundle/watch"]
      assert Sentinels.settings(ctx.db, ctx.host, "alpha-bundle/watch") == []

      assert Enum.sort(Sentinels.settings(ctx.db, ctx.host, "beta-bundle/watch")) == [
               {"WATCH_EXTRA", "d"},
               {"WATCH_TARGET", "c"}
             ]
    end
  end

  describe "supervision" do
    setup ctx do
      System.put_env("TIGHTBEAM_TOKEN", "synthetic-token")
      System.put_env("WATCH_EXTRA", "inherited-leak")

      on_exit(fn ->
        System.delete_env("TIGHTBEAM_TOKEN")
        System.delete_env("WATCH_EXTRA")
      end)

      ctx
    end

    test "a supervisor with nothing enabled starts nothing", ctx do
      learn_both!(ctx)
      start_supervisor!(ctx)
      refute File.exists?(Path.join(ctx.base, "sentinels"))
    end

    test "an unwritable sentinel directory leaves a healthy child running", ctx do
      learn_both!(ctx)

      for bundle <- @bundles do
        set_settings!(ctx, "#{bundle}/watch", %{"WATCH_TARGET" => "test", "WATCH_EXTRA" => "test"})

        enable!(ctx, "#{bundle}/watch")
      end

      File.mkdir_p!(Path.join(ctx.base, "sentinels"))
      File.write!(Path.join(ctx.base, "sentinels/alpha-bundle"), "occupied")

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          pid = start_supervisor!(ctx)
          state = :sys.get_state(pid)
          assert Map.has_key?(state.children, "beta-bundle/watch")
          refute Map.has_key?(state.children, "alpha-bundle/watch")
          assert Process.alive?(pid)
        end)

      assert log =~ "sentinel alpha-bundle/watch startup failed (File.Error, "
      refute log =~ ctx.base
      assert Sentinels.states(ctx.db, ctx.host)["alpha-bundle/watch"].state == "stopped"
    end

    test "failed executable removal retains its cause and the original startup failure", ctx do
      learn_both!(ctx)
      qualified = "alpha-bundle/watch"
      set_settings!(ctx, qualified, %{"WATCH_TARGET" => "test", "WATCH_EXTRA" => "test"})
      enable!(ctx, qualified)

      program = Path.join(ctx.base, "sentinels/alpha-bundle/watch/watch")
      File.mkdir_p!(program)
      assert {:error, unlink_reason} = File.rm(program)
      write_error = assert_raise File.Error, fn -> File.write!(program, "fixture") end

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          supervisor = start_supervisor!(ctx)
          refute Map.has_key?(:sys.get_state(supervisor).children, qualified)
        end)

      assert log =~ "sentinel executable removal failed (#{unlink_reason})"
      assert log =~ "sentinel #{qualified} startup failed (File.Error, #{write_error.reason})"
      refute log =~ ctx.base
      refute log =~ "synthetic-token"
      assert File.dir?(program)

      assert %{state: "stopped", reason: reason} = Sentinels.states(ctx.db, ctx.host)[qualified]
      assert reason == Exception.message(write_error)
    end

    test "failed Git command-byte read logs the exit status and keeps the stopped reason", ctx do
      learn_both!(ctx)
      qualified = "alpha-bundle/watch"
      set_settings!(ctx, qualified, %{"WATCH_TARGET" => "test", "WATCH_EXTRA" => "test"})
      enable!(ctx, qualified)

      git = System.find_executable("git")
      command_dir = Path.join(ctx.root, "git-command")
      File.mkdir_p!(command_dir)
      command = Path.join(command_dir, "git")

      File.write!(command, """
      #!/bin/sh
      case "$1:$2" in
        show:*:kungfu/alpha-bundle/sentinels/watch)
          printf 'synthetic-git-stderr\\n' >&2
          exit 27
          ;;
      esac
      exec "#{git}" "$@"
      """)

      File.chmod!(command, 0o755)
      path = System.fetch_env!("PATH")
      System.put_env("PATH", command_dir <> ":" <> path)

      log =
        try do
          ExUnit.CaptureLog.capture_log(fn ->
            supervisor = start_supervisor!(ctx)
            refute Map.has_key?(:sys.get_state(supervisor).children, qualified)
          end)
        after
          System.put_env("PATH", path)
        end

      assert log =~ "sentinel command-byte read failed (git show exit 27)"
      refute log =~ "synthetic-git-stderr"
      refute log =~ "kungfu/alpha-bundle/sentinels/watch"
      refute log =~ ctx.base
      assert %{state: "stopped", reason: reason} = Sentinels.states(ctx.db, ctx.host)[qualified]

      assert reason =~
               ~r/\Agit show [0-9a-f]+:kungfu\/alpha-bundle\/sentinels\/watch failed \(27\): synthetic-git-stderr\n\z/
    end

    test "an abnormal sentinel port exit logs its cause without changing supervision", ctx do
      learn_both!(ctx)
      qualified = "alpha-bundle/watch"
      set_settings!(ctx, qualified, %{"WATCH_TARGET" => "test", "WATCH_EXTRA" => "test"})
      enable!(ctx, qualified)
      supervisor = start_supervisor!(ctx)
      before = :sys.get_state(supervisor)
      port = before.children[qualified].port

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          send(supervisor, {:EXIT, port, :eio})
          send(supervisor, {:EXIT, port, {:shutdown, "private-exit-detail"}})
          send(supervisor, {:EXIT, port, :normal})
          send(supervisor, {:EXIT, self(), :eio})
          assert :sys.get_state(supervisor) == before
        end)

      assert log =~ "sentinel port exited abnormally (eio)"
      assert log =~ "sentinel port exited abnormally (shutdown)"
      assert length(Regex.scan(~r/sentinel port exited abnormally/, log)) == 2
      refute log =~ "private-exit-detail"
      refute log =~ qualified
      assert Sentinels.states(ctx.db, ctx.host)[qualified].state == "enabled"
    end

    test "failed stop and log close keep both causes while the child shuts down", ctx do
      learn_both!(ctx)
      qualified = "alpha-bundle/watch"
      set_settings!(ctx, qualified, %{"WATCH_TARGET" => "test", "WATCH_EXTRA" => "test"})
      enable!(ctx, qualified)
      supervisor = start_supervisor!(ctx)
      assert %{port: port, os_pid: os_pid} = :sys.get_state(supervisor).children[qualified]
      assert is_integer(os_pid)

      log_device =
        spawn_link(fn ->
          receive do
            {:io_request, from, reply, _request} -> send(from, {:io_reply, reply, :ok})
          end

          receive do
            {:file_request, from, reply, :close} ->
              send(from, {:file_reply, reply, {:error, :eio}})
          end
        end)

      :sys.replace_state(supervisor, fn state ->
        :ok = File.close(state.children[qualified].log)
        put_in(state.children[qualified].log, log_device)
      end)

      command_dir = Path.join(ctx.root, "stop-command")
      File.mkdir_p!(command_dir)
      command = Path.join(command_dir, "kill")

      File.write!(command, """
      #!/bin/sh
      command -p kill "$@" || exit $?
      printf '%s\\n' synthetic-stop-output
      exit 23
      """)

      File.chmod!(command, 0o755)
      {:ok, sentinel} = Sentinels.resolve(ctx.base, qualified)
      assert {:ok, %{state: "disabled"}} = Sentinels.disable(ctx.db, ctx.host, sentinel)

      path = System.fetch_env!("PATH")
      System.put_env("PATH", command_dir <> ":" <> path)

      log =
        try do
          ExUnit.CaptureLog.capture_log(fn ->
            assert :ok = SentinelSupervisor.reconcile(supervisor)
          end)
        after
          System.put_env("PATH", path)
        end

      assert log =~ "sentinel stop signal failed (exit 23)"
      assert log =~ "sentinel log close failed (eio)"
      refute log =~ "synthetic-stop-output"
      refute log =~ command_dir
      refute Map.has_key?(:sys.get_state(supervisor).children, qualified)
      assert Port.info(port) == nil
      assert %{state: "disabled"} = Sentinels.states(ctx.db, ctx.host)[qualified]
    end

    test "a missing restart notice principal keeps its refusal without a wake", ctx do
      qualified = "alpha-bundle/watch"
      missing_role = "synthetic-missing-role"
      File.write!(Path.join(ctx.bundles, "alpha-bundle/sentinels/watch"), "#!/bin/sh\nexit 3\n")
      learn_both!(ctx)
      set_settings!(ctx, qualified, %{"WATCH_TARGET" => "test", "WATCH_EXTRA" => "test"})
      {:ok, sentinel} = Sentinels.resolve(ctx.base, qualified)

      assert {:ok, %{state: "enabled"}} =
               Sentinels.enable(ctx.db, ctx.host, sentinel, "agent:" <> missing_role)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          supervisor = start_supervisor!(ctx, backoff_unit_ms: 1)

          assert wait_until(fn ->
                   Map.get(:sys.get_state(supervisor).failures, qualified, 0) >= 5
                 end)
        end)

      assert log =~ "sentinel restart notice principal resolution failed (unknown_role)"
      refute log =~ missing_role
      assert {:ok, [[0]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM wakes")
      assert %{state: "enabled"} = Sentinels.states(ctx.db, ctx.host)[qualified]
    end

    test "an unsupported restart notice principal stays private while the child restarts", ctx do
      qualified = "alpha-bundle/watch"
      principal = "process:synthetic-private-principal"
      File.write!(Path.join(ctx.bundles, "alpha-bundle/sentinels/watch"), "#!/bin/sh\nexit 3\n")
      learn_both!(ctx)
      set_settings!(ctx, qualified, %{"WATCH_TARGET" => "test", "WATCH_EXTRA" => "test"})
      {:ok, sentinel} = Sentinels.resolve(ctx.base, qualified)
      assert {:ok, %{state: "enabled"}} = Sentinels.enable(ctx.db, ctx.host, sentinel, principal)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          supervisor = start_supervisor!(ctx, backoff_unit_ms: 1)

          assert wait_until(fn ->
                   Map.get(:sys.get_state(supervisor).failures, qualified, 0) > 5
                 end)
        end)

      assert log =~ "sentinel restart notice skipped (unsupported_or_missing_principal)"
      refute log =~ "synthetic-private-principal"
      assert {:ok, [[0]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM wakes")

      assert %{state: "enabled", enabled_by: ^principal} =
               Sentinels.states(ctx.db, ctx.host)[qualified]
    end

    test "a child runs the published bytes with only its own settings and attribution", ctx do
      learn_both!(ctx)

      set_settings!(ctx, "alpha-bundle/watch", %{
        "WATCH_TARGET" => "alpha-value",
        "WATCH_EXTRA" => "e",
        "CODEX_HOME" => "/synthetic/codex-home"
      })

      set_settings!(ctx, "beta-bundle/watch", %{
        "WATCH_TARGET" => "beta-value",
        "BETA_ONLY" => "f"
      })

      enable!(ctx, "alpha-bundle/watch")
      # Removed after enable: the child must not inherit the gateway's value instead.
      true =
        Placement.unset_sentinel_env(
          ctx.db,
          ctx.host,
          "sentinel:alpha-bundle/watch",
          "WATCH_EXTRA",
          %{}
        )

      start_supervisor!(ctx)
      run_dir = Path.join([ctx.base, "sentinels", "alpha-bundle", "watch"])
      env_file = Path.join(run_dir, "env.out")
      assert wait_until(fn -> File.exists?(env_file) and File.read!(env_file) =~ "END_OF_ENV" end)

      env =
        env_file
        |> File.read!()
        |> String.split("\n", trim: true)
        |> Enum.flat_map(fn line ->
          case String.split(line, "=", parts: 2) do
            [name, value] -> [{name, value}]
            _continuation -> []
          end
        end)
        |> Map.new()

      assert env["TIGHTBEAM_AS_PROCESS"] == "sentinel:alpha-bundle/watch"
      assert env["TIGHTBEAM_BASE_DIR"] == ctx.base
      assert env["WATCH_TARGET"] == "alpha-value"
      assert env["CODEX_HOME"] == "/synthetic/codex-home"
      assert String.starts_with?(env["PATH"], "/synthetic/cli/bin:")
      refute Map.has_key?(env, "TIGHTBEAM_TOKEN")
      refute Map.has_key?(env, "WATCH_EXTRA")
      refute Map.has_key?(env, "BETA_ONLY")
      # The watcher keeps its state where it would outside Tightbeam.
      refute Map.get(env, "XDG_STATE_HOME", "") =~ ctx.base

      sha =
        :crypto.hash(:sha256, command_bytes("alpha-bundle")) |> Base.encode16(case: :lower)

      assert File.read!(Path.join(run_dir, "sentinel.log")) =~
               ~r/start alpha-bundle\/watch revision=[0-9a-f]+ sha256=#{sha}/

      assert %{state: "enabled", command_sha256: ^sha} =
               Sentinels.states(ctx.db, ctx.host)["alpha-bundle/watch"]

      refute File.exists?(Path.join([ctx.base, "sentinels", "beta-bundle"]))
    end

    test "repeated fast exits keep restarting and wake the enabler once", ctx do
      Org.create(ctx.db, %{
        session_key: Org.personal_session_key("carla"),
        kind: "main",
        display_name: "Carla",
        owner_user_id: "carla",
        origin: "user:carla",
        archetype: "default",
        host: "testhost",
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable")
      })

      owner_session = Org.personal_session_key("carla")
      busy_turn = start_busy_turn(ctx.db, owner_session)

      File.write!(Path.join(ctx.bundles, "alpha-bundle/sentinels/watch"), "#!/bin/sh\nexit 3\n")
      learn_both!(ctx)
      set_settings!(ctx, "alpha-bundle/watch", %{"WATCH_TARGET" => "a", "WATCH_EXTRA" => "b"})
      enable!(ctx, "alpha-bundle/watch")

      supervisor = start_supervisor!(ctx, backoff_unit_ms: 1)

      assert wait_until(fn ->
               match?({:ok, [[1]]}, DB.query(ctx.db, "SELECT COUNT(*) FROM wakes"))
             end)

      assert Sentinels.states(ctx.db, ctx.host)["alpha-bundle/watch"].state == "enabled"

      log =
        File.read!(Path.join([ctx.base, "sentinels", "alpha-bundle", "watch", "sentinel.log"]))

      assert length(Regex.scan(~r/ exit alpha-bundle\/watch status=3/, log)) >= 5

      assert wait_until(fn ->
               log =
                 File.read!(
                   Path.join([ctx.base, "sentinels", "alpha-bundle", "watch", "sentinel.log"])
                 )

               length(Regex.scan(~r/ exit alpha-bundle\/watch status=3/, log)) >= 6
             end)

      {:ok, wakes} =
        DB.query(ctx.db, "SELECT sessionKey,origin,prompt,obligationRef,state FROM wakes")

      assert [[session_key, "process:tightbeam", prompt, obligation_ref, "pending"]] = wakes
      assert session_key == Org.personal_session_key("carla")
      assert prompt =~ "Sentinel alpha-bundle/watch on #{ctx.host} is restarting"
      assert prompt =~ "exited 5 times in a row"
      assert obligation_ref == Wakes.sentinel_restart_notice_ref(ctx.host, "alpha-bundle/watch")

      assert [] == Sentinels.setup(ctx.base, ctx.db, ctx.host, "alpha-bundle").pending

      assert {:ok, [[1]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM wakes")

      assert :ok =
               Ledger.finish(ctx.db, busy_turn.seq, "delivered", nil,
                 owner_lease: busy_turn.owner_lease
               )

      assert {:ok, [[1]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM wakes")

      # Children that exit at once never take the supervisor down with them.
      assert Process.alive?(supervisor)
    end
  end

  defp write_bundle!(root, bundle) do
    dir = Path.join(root, bundle)
    role = "#{bundle}-role"
    File.mkdir_p!(Path.join(dir, "archetypes"))
    File.mkdir_p!(Path.join(dir, "guidance"))
    File.mkdir_p!(Path.join(dir, "sentinels"))

    File.write!(Path.join(dir, "archetypes/#{role}.toml"), """
    name = "#{role}"
    skills = []

    [guidance]
    text = '#include "#{role}.md"'
    """)

    File.write!(Path.join(dir, "guidance/#{role}.md"), "Synthetic guidance for #{bundle}.\n")
    File.write!(Path.join(dir, "setup.md"), "Synthetic setup for #{bundle}.\n")
    File.write!(Path.join(dir, "sentinels/watch"), command_bytes(bundle))

    write_manifest!(root, bundle, """
    [[sentinels]]
    name = "watch"
    command = "sentinels/watch"
    requires = ["WATCH_TARGET", "WATCH_EXTRA"]
    """)
  end

  defp write_manifest!(root, bundle, sentinels) do
    File.write!(Path.join([root, bundle, "manifest.toml"]), """
    purpose = "Synthetic sentinel proof for #{bundle}."
    root_archetype = "#{bundle}-role"

    #{sentinels}
    """)
  end

  defp add_monitor_sentinel!(ctx, bundle) do
    path = Path.join([ctx.bundles, bundle, "sentinels", "monitor"])
    File.write!(path, command_bytes(bundle <> "-monitor"))
    File.chmod!(path, 0o755)

    write_manifest!(ctx.bundles, bundle, """
    [[sentinels]]
    name = "watch"
    command = "sentinels/watch"
    requires = ["WATCH_TARGET", "WATCH_EXTRA"]

    [[sentinels]]
    name = "monitor"
    command = "sentinels/monitor"
    requires = ["MONITOR_TARGET"]
    """)
  end

  # Records its environment, then waits to be stopped.
  defp command_bytes(bundle) do
    "#!/bin/sh\n# #{bundle}\nenv > env.tmp\necho END_OF_ENV >> env.tmp\nmv env.tmp env.out\nexec sleep 600\n"
  end

  defp learn!(base, bundle) do
    case Identity.learn!(base, bundle, "test") do
      {:ok, candidate} -> {:ok, _revision} = Identity.publish_live!(base, candidate)
      other -> flunk("learn #{bundle}: #{inspect(other)}")
    end
  end

  defp learn_both!(ctx) do
    Identity.init!(ctx.base)
    Enum.each(@bundles, &learn!(ctx.base, &1))
  end

  # Appended through git's environment config so it reaches every git the
  # substrate spawns; TestCase restores the environment after each test.
  defp disable_git_auto_maintenance! do
    index = String.to_integer(System.get_env("GIT_CONFIG_COUNT", "0"))

    System.put_env(%{
      "GIT_CONFIG_COUNT" => Integer.to_string(index + 1),
      "GIT_CONFIG_KEY_#{index}" => "maintenance.auto",
      "GIT_CONFIG_VALUE_#{index}" => "false"
    })
  end

  defp set_settings!(ctx, qualified, settings) do
    for {name, value} <- settings do
      {:ok, _} =
        Placement.set_sentinel_env(
          ctx.db,
          ctx.host,
          Sentinels.scope(qualified),
          name,
          value,
          "user:carla",
          %{}
        )
    end
  end

  defp enable!(ctx, qualified) do
    {:ok, sentinel} = Sentinels.resolve(ctx.base, qualified)
    {:ok, %{state: "enabled"}} = Sentinels.enable(ctx.db, ctx.host, sentinel, "user:carla")
  end

  defp start_busy_turn(db, session_key) do
    {:appended, message} =
      Projection.append(db, %{
        session_key: session_key,
        role: "user",
        content: "[from test:sentinels]\n\nKeep the condition notice recipient busy.",
        sender: "test:sentinels"
      })

    {:ok, _seq} =
      Ledger.enqueue(db, %{
        session_key: session_key,
        message_id: message.id,
        origin: "test:sentinels",
        prompt: "Keep the condition notice recipient busy."
      })

    assert {:ok, turn} = Ledger.claim_next(db, session_key, "sentinel-condition-clear-test")
    turn
  end

  defp start_supervisor!(ctx, opts \\ []) do
    start_supervised!(
      {SentinelSupervisor,
       [
         db: ctx.db,
         base_dir: ctx.base,
         cli_bin: "/synthetic/cli/bin/tightbeam",
         host: ctx.host,
         name: :"sentinel_supervisor_#{System.unique_integer([:positive])}"
       ] ++ opts}
    )
  end

  # Check-side wait: how long to watch for an effect, never a setup budget.
  defp wait_until(fun, deadline \\ System.monotonic_time(:millisecond) + 20_000) do
    cond do
      fun.() ->
        true

      System.monotonic_time(:millisecond) > deadline ->
        false

      true ->
        Process.sleep(20)
        wait_until(fun, deadline)
    end
  end
end
