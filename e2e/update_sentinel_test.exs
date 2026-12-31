defmodule Tightbeam.E2E.UpdateSentinelTest do
  # Every installation runs the `tightbeam/updates` sentinel without being asked
  # to. It wakes Main once for each newer published release. The feed is the
  # scripted server's; the sentinel, its program, the gateway and Main are the
  # package's own. The sentinel checks the feed when it starts and then hourly, so
  # enabling it again or restarting the gateway makes it check now.
  #
  # The gateway records each launch of a sentinel it supervises, and an event
  # the launched program posts is bound to that launch. A learned probe sentinel,
  # owned by this test, keeps the reply its own post received, so the journey
  # reads the binding the program itself was given. A post that only names a
  # sentinel is filed as before and reads back as name-only.
  use Tightbeam.E2E.Case, area: "updates", harnesses: ["claude"]

  alias Tightbeam.ClientE2E.{SimClient, Substrate}
  alias Tightbeam.E2E
  alias Tightbeam.E2E.{ModelSource, Sandbox}

  @moduletag stands_in: "the published release feed"

  @sentinel "tightbeam/updates"
  @event "tightbeam/updates/available"
  @launch_env "TIGHTBEAM_SENTINEL_LAUNCH"
  # Newer than any package under test. They differ only in the build number.
  @first "999.0.0+1"
  @second "999.0.0+2"
  @third "999.0.0+3"

  # The test's own sentinel, learned from a local stand-in for a GitHub repository.
  @probe_repo "example/launch-probe"
  @probe "launch-probe/watch"
  @probe_event "launch-probe/watch/seen"

  test "a fresh installation wakes Main once per newer release", context do
    sandbox =
      Sandbox.start!(context, fn sandbox ->
        stand_in_probe_repo!(sandbox)
        publish_feed(sandbox, @first)
      end)

    {main, user} = seed_main(sandbox)
    assert_woken_once(sandbox, main, @first)
    assert sentinel(sandbox, @sentinel)["state"] == "enabled"

    # The release came from the program the gateway launched: its fact is bound
    # to the sentinel's one open launch, which the supervisor's start line logged.
    first = assert_bound_to_open_launch(sandbox, @sentinel, @event, "version", @first)

    # Posting the same release again reads back the binding it was filed with.
    replay = post!(sandbox, @sentinel, @first)
    assert replay["postOrigin"] == %{"kind" => "launch", "launchId" => first["launchId"]}
    assert_no_secret_fields(sandbox, replay)

    # The probe, once learned and enabled, posts as soon as it starts. The reply
    # it received names the launch the gateway opened for it.
    assert cli!(sandbox, ["learn", @probe_repo], ["--as-user", user])["state"] == "published"
    cli!(sandbox, ["sentinel", "enable", @probe])
    probe_first = assert_probe_reply(sandbox, 1)

    # The same release again: at the next check, and after a gateway restart.
    check_again(sandbox)
    sandbox = restart_and_check(sandbox)
    assert wakes(sandbox) == [@first]

    # The restarted probe posted again, from its new launch.
    probe_second = assert_probe_reply(sandbox, 2)
    refute probe_second["launchId"] == probe_first["launchId"]

    # The restarted gateway closed the earlier launches and runs later ones.
    for {sentinel, earlier} <- [{@sentinel, first}, {@probe, probe_first}] do
      assert is_integer(launch(sandbox, earlier["launchId"])["endedAt"])
      assert [current] = open_launches(sandbox, sentinel)
      assert current["seq"] > earlier["seq"]
    end

    # Stopping the probe closes its launch.
    cli!(sandbox, ["sentinel", "disable", @probe])

    await("the probe's launch to close", sandbox, fn ->
      open_launches(sandbox, @probe) == []
    end)

    assert %{"endReason" => "stopped"} = launch(sandbox, probe_second["launchId"])

    # A release candidate is not a published release.
    publish(sandbox, @second, true)
    check_again(sandbox)
    assert wakes(sandbox) == [@first]

    # Disabled, it stays off through a restart and misses the next release.
    cli!(sandbox, ["sentinel", "disable", @sentinel])
    publish(sandbox, @second)
    checks = checks(sandbox)
    {:ok, sandbox} = Sandbox.restart(sandbox)
    # A started sentinel checks at once, so a few seconds show it did not start.
    Process.sleep(10_000)
    assert sentinel(sandbox, @sentinel)["state"] == "disabled"
    assert checks(sandbox) == checks
    assert wakes(sandbox) == [@first]
    assert open_launches(sandbox, @sentinel) == []

    cli!(sandbox, ["sentinel", "enable", @sentinel])
    assert_woken_once(sandbox, main, @second)
    assert wakes(sandbox) == [@first, @second]

    # The new release belongs to the newest launch, not the first one.
    second = assert_bound_to_open_launch(sandbox, @sentinel, @event, "version", @second)
    refute second["launchId"] == first["launchId"]
    assert second["seq"] == Enum.max(Enum.map(launches(sandbox, @sentinel), & &1["seq"]))

    # A post that only names the sentinel, with no credential, is accepted as
    # before, wakes Main, and is recorded and read back as name-only.
    named = post!(sandbox, @sentinel, @third)
    assert named["postOrigin"] == %{"kind" => "name-only"}
    assert_no_secret_fields(sandbox, named)
    assert_woken_once(sandbox, main, @third)
    assert wakes(sandbox) == [@first, @second, @third]
    assert bound_launch(sandbox, @event, "version", @third) == :name_only
    assert post!(sandbox, @sentinel, @third)["postOrigin"] == %{"kind" => "name-only"}
  end

  test "an installation upgraded from the previous release wakes Main once", context do
    previous =
      case E2E.config().previous do
        {:ok, previous} -> previous
        {:error, reason} -> flunk("the previous release could not be prepared: #{reason}")
      end

    new = E2E.config().package

    sandbox =
      Sandbox.start!(context, &publish_feed(&1, @first),
        package: previous.package.dir,
        scripted: previous.scripted
      )

    {main, _user} = seed_main(sandbox)

    {:ok, sandbox} =
      Sandbox.restart(sandbox, fn -> :ok end, Sandbox.upgrade_env(sandbox, new), new.dir)

    assert_woken_once(sandbox, main, @first)
    assert sentinel(sandbox, @sentinel)["state"] == "enabled"
    # The upgraded gateway binds its own sentinel's release to its launch.
    assert_bound_to_open_launch(sandbox, @sentinel, @event, "version", @first)
    sandbox = restart_and_check(sandbox)
    assert wakes(sandbox) == [@first]
  end

  defp publish_feed(sandbox, version) do
    publish(sandbox, version)
    [{"TIGHTBEAM_UPDATE_FEED_URL", sandbox.scripted.url <> "/release-feed"}]
  end

  # The members of GitHub's latest-release answer that the sentinel reads.
  defp publish(sandbox, version, prerelease \\ false) do
    ModelSource.script!(sandbox.scripted, %{
      "rules" => [],
      "default" => %{"text" => "OK"},
      "release" => %{
        "tag_name" => "v" <> version,
        "html_url" => url(version),
        "draft" => false,
        "prerelease" => prerelease
      }
    })
  end

  defp url(version), do: "https://releases.example/tag/v#{version}"

  defp seed_main(sandbox) do
    {:ok, %{token: token, user_id: user}} = Sandbox.pair(sandbox)
    {:ok, main} = SimClient.seed_main("127.0.0.1", sandbox.port, token)
    {main, user}
  end

  # Main ran one turn on the release's message, which says what an administrator
  # needs to know.
  defp assert_woken_once(sandbox, main, version) do
    turns = fn ->
      Substrate.query(
        sandbox.base,
        "SELECT t.status, m.content FROM turns t JOIN messages m ON m.id=t.messageId " <>
          "WHERE t.sessionKey='#{main}' AND m.content LIKE '%Tightbeam #{version} is available%'"
      )
    end

    await("Main's turn on #{version}", sandbox, fn ->
      match?([%{"status" => "delivered"} | _], turns.())
    end)

    assert [%{"content" => content}] = turns.()
    assert content =~ "This gateway runs #{running_version(sandbox)}."
    assert content =~ url(version)
    assert content =~ "npx tightbeam@latest"
    assert content =~ "brew upgrade tightbeam"
    assert version in wakes(sandbox)
  end

  defp running_version(sandbox) do
    {200, %{"version" => version, "build" => build}} =
      SimClient.get(%{host: "127.0.0.1", port: sandbox.port, token: nil}, "/version")

    "#{version}+#{build}"
  end

  # The version named by each wake sent about a release, whoever it is for. A
  # delivery batch (`w_nb_`) is a second row that carries them.
  defp wakes(sandbox) do
    for %{"prompt" => prompt} <-
          Substrate.query(
            sandbox.base,
            "SELECT prompt FROM wakes WHERE prompt LIKE 'Tightbeam % is available.%' " <>
              "AND wakeId NOT LIKE 'w\\_nb\\_%' ESCAPE '\\' ORDER BY createdAt"
          ),
        do: prompt |> String.split(" ") |> Enum.at(1)
  end

  # A bare repository the gateway's Git fetches in place of
  # github.com/example/launch-probe. Its one sentinel posts once per start,
  # keeps the reply its post received, then runs until the gateway closes its
  # input.
  defp stand_in_probe_repo!(sandbox) do
    remotes = Path.join(sandbox.dir, "remotes")
    work = Path.join(remotes, "launch-probe.work")
    bare = Path.join(remotes, "example/launch-probe.git")
    File.mkdir_p!(Path.join(work, "sentinels"))
    File.mkdir_p!(sandbox.home)

    File.write!(Path.join(sandbox.home, ".gitconfig"), """
    [url "file://#{remotes}/example/"]
      insteadOf = https://github.com/example/
    """)

    File.write!(Path.join(work, "manifest.toml"), """
    purpose = "A synthetic sentinel that posts once each time it starts."
    root_archetype = "default"

    [[sentinels]]
    name = "watch"
    command = "sentinels/watch"
    requires = []

    [[sentinels.events]]
    name = "seen"
    description = "The probe started and posted."
    details = [
      { name = "item", description = "Which start of the probe posted." },
    ]
    """)

    File.write!(Path.join(work, "sentinels/watch"), """
    #!/bin/sh
    n=$(( $(cat starts 2>/dev/null || echo 0) + 1 ))
    echo "$n" > starts
    tightbeam sentinel post --event #{@probe_event} --key "start-$n" --detail "item=start-$n" \\
      > reply.tmp 2> post.err && mv reply.tmp "reply-$n.json"
    exec cat > /dev/null
    """)

    File.chmod!(Path.join(work, "sentinels/watch"), 0o755)
    git!(work, ["init", "--quiet", "--initial-branch=main"])
    git!(work, ["add", "-A"])
    git!(work, ["-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-qm", "probe"])
    git!(work, ["init", "--quiet", "--bare", "--initial-branch=main", bare])
    git!(work, ["push", "--quiet", bare, "main"])
  end

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
    out
  end

  # The probe's `n`th start received a reply naming its own launch: the open
  # launch of the probe, to which the gateway bound the fact it filed.
  defp assert_probe_reply(sandbox, n) do
    dir = Path.join([sandbox.base, "sentinels", @probe])
    path = Path.join(dir, "reply-#{n}.json")

    await("the probe's post from start #{n}", sandbox, fn -> File.exists?(path) end)
    reply = path |> File.read!() |> JSON.decode!()
    launch = assert_bound_to_open_launch(sandbox, @probe, @probe_event, "item", "start-#{n}")
    assert reply["postOrigin"] == %{"kind" => "launch", "launchId" => launch["launchId"]}
    assert_no_secret_fields(sandbox, reply)
    launch
  end

  # The fact is bound to the sentinel's one open launch, and the supervisor's
  # own start line in the sentinel's log names that launch and the SHA-256 of
  # the command it ran.
  defp assert_bound_to_open_launch(sandbox, sentinel, kind, field, value) do
    assert %{"endedAt" => nil} = bound = bound_launch(sandbox, kind, field, value)
    assert bound["sentinel"] == sentinel
    assert [open] = open_launches(sandbox, sentinel)
    assert open["launchId"] == bound["launchId"]
    assert bound["commandSha256"] =~ ~r/\A[0-9a-f]{64}\z/

    log = File.read!(Path.join([sandbox.base, "sentinels", sentinel, "sentinel.log"]))

    assert log =~
             ~r/start #{Regex.escape(sentinel)} revision=\S* sha256=#{bound["commandSha256"]} launch=#{bound["launchId"]}\n/

    bound
  end

  # The launch the gateway bound to the fact of `kind` whose payload has
  # `field` = `value` when it filed it, or :name_only when it has no binding.
  defp bound_launch(sandbox, kind, field, value) do
    facts =
      Substrate.query(
        sandbox.base,
        "SELECT f.id, b.launchId FROM condition_facts f " <>
          "LEFT JOIN condition_fact_sentinel_launch b ON b.factId=f.id " <>
          "WHERE f.kind='#{kind}' AND json_extract(f.payload,'$.#{field}')='#{value}'"
      )

    case facts do
      [%{"launchId" => nil}] -> :name_only
      [%{"launchId" => launch_id}] -> launch(sandbox, launch_id)
      other -> flunk("expected one #{kind} fact for #{value}, found #{length(other)}")
    end
  end

  # Launch rows as the gateway keeps them, without the credential digest column.
  defp launch(sandbox, launch_id) do
    [launch] =
      Substrate.query(sandbox.base, launch_select() <> "WHERE launchId='#{launch_id}'")

    launch
  end

  defp open_launches(sandbox, sentinel), do: launches(sandbox, sentinel, "endedAt IS NULL")

  defp launches(sandbox, sentinel, where \\ "1") do
    Substrate.query(
      sandbox.base,
      launch_select() <> "WHERE sentinel='#{sentinel}' AND #{where} ORDER BY seq"
    )
  end

  defp launch_select do
    "SELECT launchId, seq, sentinel, commandSha256, startedAt, endedAt, endReason " <>
      "FROM sentinel_launches "
  end

  # A post's public reply names at most the launch: its origin has only a kind
  # and a launch id, and no member of the reply carries the launch credential's
  # name or the digest the gateway keeps of it.
  defp assert_no_secret_fields(sandbox, reply) do
    assert Map.keys(reply["postOrigin"]) -- ["kind", "launchId"] == []
    text = JSON.encode!(reply)
    refute text =~ @launch_env
    refute text =~ ~r/credential/i

    digests =
      for %{"credentialSha256" => digest} <-
            Substrate.query(sandbox.base, "SELECT credentialSha256 FROM sentinel_launches"),
          do: digest

    assert Enum.filter(digests, &String.contains?(text, &1)) == []
  end

  # Posts the release through the packaged CLI under the sentinel's own process
  # name and without a launch credential.
  defp post!(sandbox, sentinel, version) do
    cli!(
      sandbox,
      [
        "sentinel",
        "post",
        "--event",
        @event,
        "--key",
        version,
        "--detail",
        "version=#{version}",
        "--detail",
        "url=#{url(version)}"
      ],
      ["--as-process", "sentinel:" <> sentinel]
    )
  end

  defp check_again(sandbox) do
    before = checks(sandbox)
    cli!(sandbox, ["sentinel", "enable", @sentinel])
    await_check(sandbox, before)
  end

  defp restart_and_check(sandbox) do
    before = checks(sandbox)
    {:ok, sandbox} = Sandbox.restart(sandbox)
    await_check(sandbox, before)
    sandbox
  end

  # Waits for the check, then long enough for what follows from it to be stored.
  defp await_check(sandbox, before) do
    await("a check of the feed", sandbox, fn -> checks(sandbox) > before end)
    Process.sleep(3_000)
  end

  defp checks(sandbox) do
    sandbox.scripted.requests
    |> File.stream!()
    |> Enum.count(&(JSON.decode!(&1)["api"] == "release-feed"))
  end

  defp await(what, sandbox, done?, tries \\ 240) do
    cond do
      done?.() ->
        :ok

      tries == 0 ->
        flunk(
          "#{what} did not happen; sentinels: #{inspect(cli!(sandbox, ["sentinel", "list"]))}"
        )

      true ->
        Process.sleep(500)
        await(what, sandbox, done?, tries - 1)
    end
  end

  defp sentinel(sandbox, qualified) do
    %{"sentinels" => sentinels} = cli!(sandbox, ["sentinel", "list"])
    Enum.find(sentinels, &(&1["sentinel"] == qualified))
  end

  defp cli!(sandbox, args, as \\ ["--as-process", "e2e-operator"]) do
    {out, code} =
      System.cmd(
        Path.join(sandbox.base, "bin/tightbeam"),
        args ++ as,
        cd: sandbox.dir,
        env: [
          {"HOME", sandbox.home},
          {"TMPDIR", sandbox.tmp},
          {"TIGHTBEAM_BASE_DIR", sandbox.base},
          {@launch_env, nil}
        ]
      )

    assert code == 0, "tightbeam #{Enum.join(args, " ")} exited #{code}: #{out}"
    JSON.decode!(out)
  end
end
