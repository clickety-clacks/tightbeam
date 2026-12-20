defmodule Tightbeam.E2E.UserAccountsTest do
  # Each user has a list of their accounts on other services. An agent session
  # reads its own user's list without naming the user, and an agent or a person
  # changes any user's list, all through the packaged CLI and its credentials.
  use Tightbeam.E2E.Case, area: "user-accounts", harnesses: ["codex"]

  alias Tightbeam.ClientE2E.Substrate
  alias Tightbeam.E2E.Sandbox

  test "agents and people keep each user's accounts, and they survive a restart", context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0"])
    owner = ctx.client.user_id
    agent = session_dir(ctx, ctx.main_key)
    person = ctx.sandbox.dir

    ok!(ctx, person, ["add-user", "sam", "--as-user", owner])
    assert ok!(ctx, agent, ["user-accounts"]) == %{"userId" => owner, "accounts" => []}

    # An agent adds to its own user's list; the second default takes the mark.
    ok!(ctx, agent, ["user-account-add", "github", "octocat", "--default"])
    ok!(ctx, agent, ["user-account-add", "github", "octocat-work"])
    ok!(ctx, agent, ["user-account-add", "Jira Cloud", "octo@example.com", "--default"])

    assert list(ctx, agent) ==
             {owner,
              [
                {"Jira Cloud", "octo@example.com", true},
                {"github", "octocat", true},
                {"github", "octocat-work", false}
              ]}

    ok!(ctx, agent, ["user-account-default", "github", "octocat-work"])

    # An agent adds to another user's list, and a person reads and changes both.
    ok!(ctx, agent, ["user-account-add", "github", "sam-example", "--user", "sam"])
    as_sam = ["--as-user", "sam"]
    assert list(ctx, person, as_sam) == {"sam", [{"github", "sam-example", false}]}
    ok!(ctx, person, ["user-account-add", "github", "sam-example", "--default"] ++ as_sam)

    ok!(
      ctx,
      person,
      ["user-account-remove", "Jira Cloud", "octo@example.com", "--user", owner] ++ as_sam
    )

    owner_list =
      {owner, [{"github", "octocat", false}, {"github", "octocat-work", true}]}

    sam_list = {"sam", [{"github", "sam-example", true}]}
    assert list(ctx, agent) == owner_list
    assert list(ctx, agent, ["--user", "sam"]) == sam_list

    # A name that is not there changes nothing and says so.
    assert refused!(ctx, agent, ["user-account-default", "github", "nobody"]) =~ "not_found"
    assert refused!(ctx, agent, ["user-account-remove", "github", "nobody"]) =~ "not_found"
    assert refused!(ctx, agent, ["user-accounts", "--user", "nobody"]) =~ "unknown_user"
    assert refused!(ctx, person, ["user-accounts", "--as-process", "e2e"]) =~ "--user"
    assert list(ctx, agent) == owner_list

    {:ok, sandbox} = Sandbox.restart(ctx.sandbox)
    ctx = %{ctx | sandbox: sandbox, gateway: sandbox.gateway}
    assert list(ctx, agent) == owner_list
    assert list(ctx, person, ["--user", "sam", "--as-user", owner]) == sam_list

    assert_rows(ctx, rows)
  end

  # An agent's workdir: the CLI finds the session's credential there.
  defp session_dir(ctx, session_key) do
    [%{"cliToken" => token}] =
      Substrate.query(
        ctx.base_dir,
        "SELECT cliToken FROM sessions WHERE sessionKey='#{session_key}'"
      )

    dir = Path.join(ctx.sandbox.dir, "agent")
    File.mkdir_p!(dir)

    File.write!(
      Path.join(dir, ".tightbeam-session"),
      JSON.encode!(%{
        url: "http://127.0.0.1:#{ctx.port}",
        token: token,
        sessionKey: session_key
      })
    )

    dir
  end

  defp list(ctx, dir, flags \\ []) do
    %{"userId" => user, "accounts" => accounts} = ok!(ctx, dir, ["user-accounts" | flags])
    {user, Enum.map(accounts, &{&1["service"], &1["account"], &1["default"]})}
  end

  defp ok!(ctx, dir, args) do
    {out, code} = cli(ctx, dir, args)
    assert code == 0, "tightbeam #{Enum.join(args, " ")} exited #{code}: #{out}"
    JSON.decode!(out)
  end

  defp refused!(ctx, dir, args) do
    {out, code} = cli(ctx, dir, args)
    assert code != 0, "tightbeam #{Enum.join(args, " ")} was accepted: #{out}"
    out
  end

  defp cli(ctx, dir, args) do
    System.cmd(Path.join(ctx.base_dir, "bin/tightbeam"), args,
      cd: dir,
      stderr_to_stdout: true,
      env: [
        {"HOME", ctx.sandbox.home},
        {"TMPDIR", ctx.sandbox.tmp},
        {"TIGHTBEAM_BASE_DIR", ctx.base_dir}
      ]
    )
  end
end
