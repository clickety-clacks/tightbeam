defmodule Tightbeam.E2E.UpdateSentinelTest do
  # Every installation runs the `tightbeam/updates` sentinel without being asked
  # to. It wakes Main once for each newer published release. The feed is the
  # scripted server's; the sentinel, its program, the gateway and Main are the
  # package's own. The sentinel checks the feed when it starts and then hourly, so
  # enabling it again or restarting the gateway makes it check now.
  use Tightbeam.E2E.Case, area: "updates", harnesses: ["claude"]

  alias Tightbeam.ClientE2E.{SimClient, Substrate}
  alias Tightbeam.E2E
  alias Tightbeam.E2E.{ModelSource, Sandbox}

  @moduletag stands_in: "the published release feed"

  @sentinel "tightbeam/updates"
  # Newer than any package under test. They differ only in the build number.
  @first "999.0.0+1"
  @second "999.0.0+2"

  test "a fresh installation wakes Main once per newer release", context do
    sandbox = Sandbox.start!(context, &publish_feed(&1, @first))
    main = seed_main(sandbox)
    assert_woken_once(sandbox, main, @first)
    assert sentinel(sandbox)["state"] == "enabled"

    # The same release again: at the next check, and after a gateway restart.
    check_again(sandbox)
    sandbox = restart_and_check(sandbox)
    assert wakes(sandbox) == [@first]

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

    cli!(sandbox, ["sentinel", "enable", @sentinel])
    assert_woken_once(sandbox, main, @second)
    assert wakes(sandbox) == [@first, @second]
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

  defp cli!(sandbox, args) do
    {out, code} =
      System.cmd(
        Path.join(sandbox.base, "bin/tightbeam"),
        args ++ ["--as-process", "e2e-operator"],
        cd: sandbox.dir,
        env: [
          {"HOME", sandbox.home},
          {"TMPDIR", sandbox.tmp},
          {"TIGHTBEAM_BASE_DIR", sandbox.base}
        ]
      )

    assert code == 0, "tightbeam #{Enum.join(args, " ")} exited #{code}: #{out}"
    JSON.decode!(out)
  end
end
