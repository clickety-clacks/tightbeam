defmodule Tightbeam.E2E.IdentitySharedManualTest do
  # An admin replaces the org's shared operating manual with the packaged
  # CLI, and every archetype is served the new text: the org's own flat
  # archetype and a learned kungfu bundle's qualified one. Publishing the
  # earlier text through the same command reverses it.
  #
  # An org on the previous release (core's upgrade test's) upgrades to the
  # package under test the way docs/UPGRADE.md says: install it over the same
  # base, `identity relearn`, `identity apply --all`. Its archetypes are then
  # served the release's own Harklight sections of the operating manual.
  use Tightbeam.E2E.Case, area: "identity"

  alias Tightbeam.ClientE2E.SimClient
  alias Tightbeam.E2E
  alias Tightbeam.E2E.Sandbox

  @marker "E2E shared manual marker: every archetype reads this line."

  test "identity edit --operating-manual reaches flat and qualified archetypes and reverses",
       context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0"])
    user = ctx.client.user_id

    {:ok, _} = cli(ctx, ["learn", "uncle-enzo", "--as-user", user])
    archetypes = ["default", "uncle-enzo.generic"]

    before_status = Map.new(archetypes, &{&1, guidance(ctx, &1, user)})

    for {archetype, served} <- before_status do
      assert served != %{}, "identity status #{archetype} served no guidance"
      for {_harness, text} <- served, do: refute(text =~ @marker)
    end

    manual_path = Path.join([ctx.base_dir, "identity", "guidance", "operating-manual.md"])
    prior = File.read!(manual_path)
    prior_file = Path.join(ctx.sandbox.tmp, "manual-before.md")
    File.write!(prior_file, prior)

    edited_file = Path.join(ctx.sandbox.tmp, "manual.md")
    File.write!(edited_file, prior <> "\n## E2E shared section\n\n" <> @marker <> "\n")

    {:ok, published} =
      cli(ctx, ["identity", "edit", "--operating-manual", "--file", edited_file, "--as-user", user])

    published_revision = published["liveRevision"] || published["live_revision"]
    assert is_binary(published_revision), "edit returned #{inspect(published)}"
    assert status(ctx, user)["liveRevision"] == published_revision

    for archetype <- archetypes do
      served = guidance(ctx, archetype, user)

      for {harness, text} <- served,
          do: assert(text =~ @marker, "#{archetype}/#{harness} was not served the edited manual")
    end

    {:ok, reversed} =
      cli(ctx, ["identity", "edit", "--operating-manual", "--file", prior_file, "--as-user", user])

    reversed_revision = reversed["liveRevision"] || reversed["live_revision"]
    assert is_binary(reversed_revision) and reversed_revision != published_revision
    assert File.read!(manual_path) == prior

    for archetype <- archetypes do
      assert guidance(ctx, archetype, user) == before_status[archetype],
             "#{archetype} guidance did not return to its earlier text"
    end

    File.write!(
      Path.join(ctx.sandbox.dir, "shared-manual.txt"),
      "published=#{published_revision}\nreversed=#{reversed_revision}\n"
    )

    assert_rows(ctx, rows)
  end

  test "upgrade from the previous release, relearn and apply serve the release's Harklight manual sections",
       context do
    previous =
      case E2E.config().previous do
        {:ok, previous} -> previous
        {:error, reason} -> flunk("the previous release could not be prepared: #{reason}")
      end

    old = previous.package
    current = E2E.config().package

    # The previous release is driven only through its packaged CLI with the
    # installation's own credential, as an operator's process; the sim client
    # enrolls once the package under test runs.
    sandbox =
      Sandbox.start!(context, fn _ -> [] end, package: old.dir, scripted: previous.scripted)

    ctx = %{base_dir: sandbox.base, sandbox: sandbox}
    operator = ["--as-process", "e2e-upgrade"]

    {:ok, _} = cli(ctx, ["learn", "uncle-enzo" | operator])
    archetypes = ["default", "uncle-enzo.generic"]
    old_sections = harklight_sections(old.dir)
    new_sections = harklight_sections(current.dir)

    assert new_sections != [],
           "the package under test's operating manual has no Harklight section"

    for archetype <- archetypes do
      {:ok, before} = cli(ctx, ["identity", "status", archetype | operator])

      assert before["guidance"] not in [nil, %{}],
             "#{old.tag} served #{archetype} no guidance"
    end

    {:ok, sandbox} =
      Sandbox.restart(
        ctx.sandbox,
        fn -> :ok end,
        Sandbox.upgrade_env(ctx.sandbox, current),
        current.dir
      )

    {:ok, %{token: token, user_id: user}} = Sandbox.pair(sandbox)
    {:ok, _main} = SimClient.seed_main("127.0.0.1", sandbox.port, token)
    ctx = %{ctx | sandbox: sandbox}

    {:ok, relearned} = cli(ctx, ["identity", "relearn", "--as-user", user])
    {:ok, applied} = cli(ctx, ["identity", "apply", "--all", "--as-user", user])

    status = status(ctx, user)
    assert status["conflicts"] in [nil, []], "identity status after relearn: #{inspect(status)}"

    # A section the release changed is served in its new text only.
    retired = old_sections -- new_sections

    for archetype <- archetypes do
      served = guidance(ctx, archetype, user)
      assert served != %{}, "#{archetype} was served no guidance after the upgrade"

      for {harness, text} <- served do
        for section <- new_sections do
          assert String.contains?(text, section),
                 "#{archetype}/#{harness} was not served this Harklight section of the release:\n" <>
                   hd(String.split(section, "\n"))
        end

        for section <- retired, not String.contains?(Enum.join(new_sections, "\n"), section) do
          refute String.contains?(text, section),
                 "#{archetype}/#{harness} is still served #{old.tag}'s text of " <>
                   hd(String.split(section, "\n"))
        end
      end
    end

    File.write!(
      Path.join(ctx.sandbox.dir, "upgrade-relearn.txt"),
      "from=#{old.tag} #{old.sha256}\nto=#{current.version} #{current.sha256}\n" <>
        "changed_sections=#{length(retired)}\nrelearn=#{JSON.encode!(relearned)}\n" <>
        "apply=#{JSON.encode!(applied)}\n"
    )
  end

  # The operating manual's sections whose heading names Harklight, each from its
  # heading to the next heading of the same or a higher level.
  defp harklight_sections(package_dir) do
    [manual] =
      Path.wildcard(
        Path.join(package_dir, "release/lib/tightbeam-*/priv/guidance/operating-manual.md")
      )

    lines = manual |> File.read!() |> String.split("\n")
    level = fn line -> Regex.run(~r/^(#+) /, line, capture: :all_but_first) end

    lines
    |> Enum.with_index()
    |> Enum.filter(fn {line, _} -> level.(line) && line =~ ~r/Harklight/ end)
    |> Enum.map(fn {heading, i} ->
      [hashes] = level.(heading)

      body =
        lines
        |> Enum.drop(i + 1)
        |> Enum.take_while(fn line ->
          case level.(line) do
            [other] -> String.length(other) > String.length(hashes)
            nil -> true
          end
        end)

      Enum.join([heading | body], "\n") |> String.trim_trailing()
    end)
  end

  defp guidance(ctx, archetype, user) do
    {:ok, status} = cli(ctx, ["identity", "status", archetype, "--as-user", user])
    status["guidance"] || %{}
  end

  defp status(ctx, user) do
    {:ok, status} = cli(ctx, ["identity", "status", "--as-user", user])
    status
  end

  defp cli(ctx, args) do
    {out, code} =
      System.cmd(Path.join(ctx.base_dir, "bin/tightbeam"), args,
        cd: ctx.sandbox.dir,
        env: [
          {"HOME", ctx.sandbox.home},
          {"TMPDIR", ctx.sandbox.tmp},
          {"TIGHTBEAM_BASE_DIR", ctx.base_dir}
        ]
      )

    assert code == 0, "tightbeam #{Enum.join(args, " ")} exited #{code}: #{out}"
    {:ok, JSON.decode!(out)}
  end
end
