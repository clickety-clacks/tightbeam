defmodule Tightbeam.E2E.UpdateSentinelTest do
  # Every installation runs the `tightbeam/updates` sentinel without being asked
  # to. It wakes Main once for each newer published release. The feed is the
  # scripted server's; the sentinel, its program, the gateway and Main are the
  # package's own. The sentinel checks the feed when it starts and then hourly, so
  # enabling it again or restarting the gateway makes it check now.
  #
  # The gateway records each launch of the sentinel it supervises, and a release
  # the running program posts is bound to that launch. A post that only names the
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

  test "a fresh installation wakes Main once per newer release", context do
    sandbox = Sandbox.start!(context, &publish_feed(&1, @first))
    main = seed_main(sandbox)
    assert_woken_once(sandbox, main, @first)
    assert sentinel(sandbox)["state"] == "enabled"

    # The release came from the program the gateway launched: the fact is bound
    # to the open launch whose start the supervisor logged, and the running
    # child holds exactly that launch's credential.
    first = assert_bound_to_open_launch(sandbox, @first)
    credential = child_credential(sandbox)
    assert digest(credential) == first["credentialSha256"]

    # Posting the same release again reads back the binding it was filed with.
    # The reply names the launch, never its credential.
    replay = post!(sandbox, @first)
    assert replay["postOrigin"] == %{"kind" => "launch", "launchId" => first["launchId"]}
    assert_no_credential(sandbox, credential, replay)

    # The same release again: at the next check, and after a gateway restart.
    check_again(sandbox)
    sandbox = restart_and_check(sandbox)
    assert wakes(sandbox) == [@first]

    # The restarted gateway closed the first launch and runs a later one.
    assert %{"endedAt" => ended} = launch(sandbox, first["launchId"])
    assert is_integer(ended)
    assert [current] = open_launches(sandbox)
    assert current["seq"] > first["seq"]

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
    assert sentinel(sandbox)["state"] == "disabled"
    assert checks(sandbox) == checks
    assert wakes(sandbox) == [@first]
    assert open_launches(sandbox) == []

    cli!(sandbox, ["sentinel", "enable", @sentinel])
    assert_woken_once(sandbox, main, @second)
    assert wakes(sandbox) == [@first, @second]

    # The new release belongs to the newest launch, not the first one.
    second = assert_bound_to_open_launch(sandbox, @second)
    refute second["launchId"] == first["launchId"]
    assert second["seq"] == Enum.max(Enum.map(launches(sandbox), & &1["seq"]))

    # A post that only names the sentinel, with no credential, is accepted as
    # before, wakes Main, and is recorded and read back as name-only.
    named = post!(sandbox, @third)
    assert named["postOrigin"] == %{"kind" => "name-only"}
    assert_woken_once(sandbox, main, @third)
    assert wakes(sandbox) == [@first, @second, @third]
    assert bound_launch(sandbox, @third) == :name_only
    assert post!(sandbox, @third)["postOrigin"] == %{"kind" => "name-only"}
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

    main = seed_main(sandbox)

    {:ok, sandbox} =
      Sandbox.restart(sandbox, fn -> :ok end, Sandbox.upgrade_env(sandbox, new), new.dir)

    assert_woken_once(sandbox, main, @first)
    assert sentinel(sandbox)["state"] == "enabled"
    # The upgraded gateway binds its own sentinel's release to its launch.
    assert_bound_to_open_launch(sandbox, @first)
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
    {:ok, %{token: token}} = Sandbox.pair(sandbox)
    {:ok, main} = SimClient.seed_main("127.0.0.1", sandbox.port, token)
    main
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

  # The release's fact is bound to this sentinel's one open launch, and the
  # supervisor's own start line in the sentinel's log names that launch and the
  # SHA-256 of the command it ran.
  defp assert_bound_to_open_launch(sandbox, version) do
    assert %{"sentinel" => @sentinel, "endedAt" => nil} = bound = bound_launch(sandbox, version)
    assert [open] = open_launches(sandbox)
    assert open["launchId"] == bound["launchId"]
    assert bound["commandSha256"] =~ ~r/\A[0-9a-f]{64}\z/
    assert bound["credentialSha256"] =~ ~r/\A[0-9a-f]{64}\z/

    log = File.read!(log_path(sandbox))

    assert log =~
             ~r/start #{Regex.escape(@sentinel)} revision=\S* sha256=#{bound["commandSha256"]} launch=#{bound["launchId"]}\n/

    bound
  end

  # The launch the gateway bound to `version`'s fact when it filed it, or
  # :name_only when the fact has no binding.
  defp bound_launch(sandbox, version) do
    facts =
      Substrate.query(
        sandbox.base,
        "SELECT f.id, b.launchId FROM condition_facts f " <>
          "LEFT JOIN condition_fact_sentinel_launch b ON b.factId=f.id " <>
          "WHERE f.kind='#{@event}' AND json_extract(f.payload,'$.version')='#{version}'"
      )

    case facts do
      [%{"launchId" => nil}] -> :name_only
      [%{"launchId" => launch_id}] -> launch(sandbox, launch_id)
      other -> flunk("expected one fact for #{version}, found #{length(other)}")
    end
  end

  defp launch(sandbox, launch_id) do
    [launch] = launches(sandbox, "launchId='#{launch_id}'")
    launch
  end

  defp open_launches(sandbox), do: launches(sandbox, "endedAt IS NULL")

  defp launches(sandbox, where \\ "1") do
    Substrate.query(
      sandbox.base,
      "SELECT launchId, seq, sentinel, commandSha256, credentialSha256, startedAt, endedAt, " <>
        "endReason FROM sentinel_launches WHERE sentinel='#{@sentinel}' AND #{where} ORDER BY seq"
    )
  end

  # The credential in the environment of the sentinel's running program: the
  # process the gateway started for this sandbox, found by the attribution and
  # base it gave the child. Never printed.
  defp child_credential(sandbox) do
    marks = ["TIGHTBEAM_AS_PROCESS=sentinel:#{@sentinel}", "TIGHTBEAM_BASE_DIR=#{sandbox.base}"]
    prefix = @launch_env <> "="

    values =
      for env <- process_environments(),
          Enum.all?(marks, &(&1 in env)),
          entry <- env,
          String.starts_with?(entry, prefix),
          uniq: true,
          do: String.replace_prefix(entry, prefix, "")

    case values do
      [credential] when credential != "" -> credential
      _ -> flunk("expected one running child with a launch credential, found #{length(values)}")
    end
  end

  defp process_environments do
    if File.dir?("/proc/self") do
      for dir <- Path.wildcard("/proc/[0-9]*"),
          {:ok, raw} <- [File.read(Path.join(dir, "environ"))],
          do: String.split(raw, <<0>>, trim: true)
    else
      {out, 0} = System.cmd("ps", ["-E", "-ww", "-ax", "-o", "command="])
      for line <- String.split(out, "\n", trim: true), do: String.split(line, " ")
    end
  end

  # The credential appears in nothing the gateway shows or stores: the post's
  # reply, the sentinel list, the sentinel's log, the launch rows (which keep
  # only its digest) or the filed facts.
  defp assert_no_credential(sandbox, credential, reply) do
    stored =
      Substrate.query(sandbox.base, "SELECT * FROM sentinel_launches") ++
        Substrate.query(sandbox.base, "SELECT * FROM condition_facts WHERE kind='#{@event}'")

    leaked =
      for {where, text} <- [
            {"post reply", JSON.encode!(reply)},
            {"sentinel list", JSON.encode!(cli!(sandbox, ["sentinel", "list"]))},
            {"sentinel log", File.read!(log_path(sandbox))},
            {"stored rows", JSON.encode!(stored)}
          ],
          String.contains?(text, credential),
          do: where

    assert leaked == []
    refute JSON.encode!(reply) =~ @launch_env
  end

  defp log_path(sandbox), do: Path.join([sandbox.base, "sentinels", @sentinel, "sentinel.log"])

  defp digest(value), do: :crypto.hash(:sha256, value) |> Base.encode16(case: :lower)

  # Posts the release through the packaged CLI under the sentinel's own process
  # name and without a launch credential.
  defp post!(sandbox, version) do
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
      "sentinel:" <> @sentinel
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

  defp sentinel(sandbox) do
    %{"sentinels" => sentinels} = cli!(sandbox, ["sentinel", "list"])
    Enum.find(sentinels, &(&1["sentinel"] == @sentinel))
  end

  defp cli!(sandbox, args, process \\ "e2e-operator") do
    {out, code} =
      System.cmd(
        Path.join(sandbox.base, "bin/tightbeam"),
        args ++ ["--as-process", process],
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
