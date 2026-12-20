defmodule Tightbeam.E2E.CodexRejectedSignInTest do
  # A sign-in OpenAI rejected, and that later works again, is usable again with
  # no new sign-in, wherever Tightbeam recorded the rejection: the provider
  # account's rejected mark, for the shared login and for a separate account,
  # and the terminal mark in the credential metadata when provider accounts are
  # off. The same sign-in rejected once more is recorded once more.
  #
  # Every mark here is made by the real rejection path: the real Codex and its
  # real ACP adapter run on the login, OpenAI stops accepting it, the adapter
  # loads another session and reports that no account is signed in, and
  # Tightbeam confirms that with OpenAI and records it. Only OpenAI is stood in
  # for, by the scripted model server, whose "codex_login" says whether it
  # accepts the login at that moment. The route reopens the way it does after a
  # sign-in: Tightbeam's recovery check runs Codex on the login and gets an
  # answer.
  #
  # Signing in again on the shared login ends its rejected mark the same way, as
  # a new sign-in, and the messages held meanwhile run.
  use Tightbeam.E2E.Case, area: "converse", harnesses: ["codex"]

  import Tightbeam.E2E.Accounts

  alias Tightbeam.ClientE2E.Substrate
  alias Tightbeam.E2E
  alias Tightbeam.E2E.Sandbox

  @moduletag timeout: 30 * 60_000
  @moduletag stands_in: "OpenAI's account, sign-in and model endpoints"

  test "a renewed sign-in loses its rejected mark and can be rejected again", context do
    {ctx, rows} = sign_in_shared(context, accounts: true)
    ctx = reject(ctx)
    assert await(fn -> shared_login(ctx) == rejected() end), failure(ctx, "not rejected")
    assert [_] = rejections(ctx)
    assert route_parked?(ctx)

    ctx = renew(ctx)
    assert await(fn -> shared_login(ctx) == working() end), failure(ctx, "mark not cleared")
    answered!(ctx, ctx.main_key)

    # The same sign-in, rejected a second time.
    ctx = reject(ctx)
    assert await(fn -> shared_login(ctx) == rejected() end), failure(ctx, "not rejected again")
    assert [signed_in_at, signed_in_at] = rejections(ctx)
    assert route_parked?(ctx)

    assert [%{"state" => "open"}] =
             Enum.filter(auth_incidents(ctx), &(&1["state"] == "open"))

    ctx = renew(ctx)
    assert await(fn -> shared_login(ctx) == working() end), failure(ctx, "second mark stands")
    answered!(ctx, ctx.main_key)
    assert_rows(ctx, rows)
  end

  test "a working usage read clears the rejected mark", context do
    {ctx, rows} = sign_in_shared(context, accounts: true)
    ctx = reject(ctx)
    assert await(fn -> shared_login(ctx) == rejected() end), failure(ctx, "not rejected")

    # The login is fresh, so no renewal is due: the usage read is what sees it
    # working.
    openai!(ctx, "working")
    File.write!(Path.join(ctx.sandbox.dir, "capacity.txt"), capacity!(ctx))
    assert await(fn -> shared_login(ctx) == working() end), failure(ctx, "mark not cleared")
    refute File.read!(ctx.gateway.log_path) =~ "renewed before it expired"
    answered!(ctx, ctx.main_key)
    assert_rows(ctx, rows)
  end

  @tag stands_in: "OpenAI's endpoints and codex login's browser sign-in"
  test "signing in again on the shared login clears its mark and runs held messages", context do
    {ctx, rows} = sign_in_shared(context, accounts: true)
    ctx = reject(ctx)
    assert await(fn -> shared_login(ctx) == rejected() end), failure(ctx, "not rejected")
    assert route_parked?(ctx)
    before = signed_in_at(ctx)

    held = ask(ctx, ctx.main_key)
    Process.sleep(5_000)
    refute answer?(ctx, ctx.main_key, held)

    openai!(ctx, "working")
    onboard!(ctx, shared())

    # Only a sign-in moves signedInAt; a renewal or a usage read does not.
    assert shared_login(ctx) == working(), failure(ctx, "mark not cleared")
    assert signed_in_at(ctx) > (before || 0)
    assert await(fn -> answer?(ctx, ctx.main_key, held) end), failure(ctx, "message still held")
    refute route_parked?(ctx)
    assert_rows(ctx, rows)
  end

  @tag stands_in: "OpenAI's endpoints and codex login's browser sign-in"
  test "a ChatGPT sign-in replaces a shared API key on its account", context do
    ctx = journey_ctx(context, &(stand_in!(&1) ++ env(accounts: true)))
    {ctx, rows} = walk(ctx, ["J0"], %{"codex_login" => "working"})
    openai!(ctx, "working")
    assert await(fn -> shared_kind(ctx) == "api_key" end), failure(ctx, "no API key account")

    onboard!(ctx, shared())

    # Usage reads and automatic switching go by the account's kind.
    assert shared_kind(ctx) == "subscription"
    assert shared_login(ctx) == working()
    assert_rows(ctx, rows)
  end

  test "without provider accounts a renewed sign-in loses its terminal mark", context do
    {ctx, rows} = sign_in_shared(context, accounts: false)
    ctx = reject(ctx)
    assert await(fn -> metadata(ctx)["terminal"] == true end), failure(ctx, "not rejected")

    ctx = renew(ctx)
    assert await(fn -> metadata(ctx)["terminal"] == false end), failure(ctx, "mark not cleared")
    answered!(ctx, ctx.main_key)
    assert_rows(ctx, rows)
  end

  @tag stands_in: "OpenAI's endpoints and codex login's browser sign-in"
  test "a separate account's sign-in is renewed and its mark cleared", context do
    # The shared login stays the sandbox's API key.
    ctx = journey_ctx(context, &(stand_in!(&1) ++ env(accounts: true)))
    {ctx, rows} = walk(ctx, ["J0"], %{"codex_login" => "working"})
    openai!(ctx, "working")
    login = add_second!(ctx)
    assert [%{"id" => id, "loginState" => "signed_in"}] = separate_accounts(ctx)

    ctx =
      ctx
      |> Map.put(:sessions, for(n <- ["one", "two"], do: spawn!(ctx, n, ["--account", id])))
      |> reject()

    assert await(fn -> match?([%{"loginState" => "needs_sign_in"}], separate_accounts(ctx)) end),
           failure(ctx, "not rejected")

    ctx = renew(ctx, login)

    assert await(fn -> match?([%{"loginState" => "signed_in"}], separate_accounts(ctx)) end),
           failure(ctx, "mark not cleared")

    assert File.read!(ctx.gateway.log_path) =~
             "sign-in for codex account #{id} on #{E2E.machine()} renewed before it expired"

    answered!(ctx, hd(ctx.sessions))
    assert_rows(ctx, rows)
  end

  # --- the login, as OpenAI and Codex see it ---------------------------------

  # Codex runs with one session open when OpenAI stops accepting the login; the
  # other session is then loaded. Its sign-in check was unavailable when it
  # started, so it asks again for that load.
  defp reject(%{sessions: [open, other]} = ctx) do
    for session <- ctx.sessions, do: answered!(ctx, session)
    openai!(ctx, "unavailable")
    ctx = restart(ctx)
    answered!(ctx, open)
    openai!(ctx, "rejected")
    ask(ctx, other)
    ctx
  end

  # OpenAI accepts the login again, and its file is six days old, which is when
  # Codex's adapter says it is due.
  defp renew(ctx, login \\ nil) do
    openai!(ctx, "working")
    login = login || Path.join(codex_home(ctx), "auth.json")
    restart(ctx, fn -> File.touch!(login, System.os_time(:second) - 6 * 86_400) end)
  end

  defp openai!(ctx, codex_login), do: script!(ctx, [], [], %{"codex_login" => codex_login})

  # Starts the sandbox with a ChatGPT login in place of its placeholder API key.
  defp sign_in_shared(context, opts) do
    ctx = journey_ctx(context, &(sign_in_shared!(&1) ++ env(opts)))
    {ctx, rows} = walk(ctx, ["J0"], %{"codex_login" => "working"})
    openai!(ctx, "working")
    answered!(ctx, ctx.main_key)
    {Map.put(ctx, :sessions, [ctx.main_key, spawn!(ctx, "other")]), rows}
  end

  defp env(accounts: accounts?) do
    [
      {"TIGHTBEAM_SIGN_IN_RENEWAL", "true"},
      {"TIGHTBEAM_PROVIDER_ACCOUNTS_ENABLED", if(accounts?, do: "1", else: "0")}
    ]
  end

  # --- driving the gateway ---------------------------------------------------

  # An earlier boot's log is moved aside, so a line found is from this one.
  defp restart(ctx, while_stopped \\ fn -> :ok end) do
    log = ctx.gateway.log_path

    stopped = fn ->
      while_stopped.()
      File.rename!(log, log <> ".boot-#{System.unique_integer([:positive])}")
    end

    {:ok, sandbox} = Sandbox.restart(ctx.sandbox, stopped)
    %{ctx | gateway: sandbox.gateway, sandbox: sandbox}
  end

  # Each question has its own letter, so its answer is told from any other.
  defp ask(ctx, session) do
    n = Process.get(:asked, ?A)
    Process.put(:asked, n + 1)
    cli!(ctx, ["wake", "--session", session, "--prompt", "Please answer ASK-#{<<n>>}"])
    "DONE-#{<<n>>}"
  end

  defp answered!(ctx, session) do
    answer = ask(ctx, session)

    assert await(fn -> answer?(ctx, session, answer) end),
           failure(ctx, "no #{answer} from #{session}")
  end

  defp answer?(ctx, session, answer) do
    ctx.base_dir
    |> Substrate.messages(session)
    |> Enum.any?(&(&1["role"] == "assistant" and to_string(&1["content"]) =~ answer))
  end

  defp capacity!(ctx), do: cli!(ctx, ["capacity", "--refresh", "--json"])

  # --- what Tightbeam recorded -----------------------------------------------

  defp rejected, do: ["needs_sign_in", "rejected_by_provider"]
  defp working, do: ["signed_in", "ok"]

  defp shared_login(ctx) do
    case Substrate.query(
           ctx.base_dir,
           "SELECT loginState, loginReason FROM provider_accounts " <>
             "WHERE harness='codex' AND slot='shared'"
         ) do
      [row] -> [row["loginState"], row["loginReason"]]
      other -> other
    end
  end

  defp shared_kind(ctx) do
    case Substrate.query(
           ctx.base_dir,
           "SELECT kind FROM provider_accounts WHERE harness='codex' AND slot='shared'"
         ) do
      [row] -> row["kind"]
      _ -> nil
    end
  end

  defp signed_in_at(ctx) do
    [row] =
      Substrate.query(
        ctx.base_dir,
        "SELECT signedInAt FROM provider_accounts WHERE harness='codex' AND slot='shared'"
      )

    row["signedInAt"]
  end

  defp separate_accounts(ctx) do
    Substrate.query(
      ctx.base_dir,
      "SELECT id, loginState, loginReason FROM provider_accounts " <>
        "WHERE harness='codex' AND slot LIKE 'acct_%'"
    )
  end

  defp rejections(ctx) do
    ctx.base_dir
    |> Substrate.query("SELECT signedInAt FROM account_login_failures")
    |> Enum.map(& &1["signedInAt"])
  end

  defp route_parked?(ctx),
    do: Substrate.query(ctx.base_dir, "SELECT adapterKey FROM account_route_parks") != []

  defp auth_incidents(ctx) do
    Substrate.query(
      ctx.base_dir,
      "SELECT state FROM harness_health_incidents " <>
        "WHERE harness='codex' AND failureClass='auth-dead'"
    )
  end

  defp metadata(ctx) do
    [codex_home(ctx), ".tightbeam", "credential.json"]
    |> Path.join()
    |> File.read!()
    |> JSON.decode!()
  end

  defp codex_home(ctx), do: Path.join([ctx.base_dir, "homes", E2E.machine(), "codex"])
end
