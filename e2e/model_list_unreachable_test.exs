defmodule Tightbeam.E2E.ModelListUnreachableTest do
  # When Tightbeam cannot connect to the provider for a harness's model list, it
  # keeps the models it already had and waits a minute, counted from the failed
  # attempt, before trying again, however often the list is read. A new sign-in
  # still re-reads the list at once.
  #
  # The packaged gateway, its CLI and its real model-list check run here, with
  # a Codex subscription login. OpenAI is the scripted model server. The
  # connection failure is real: while the test holds the connection cut, the
  # `curl` on the gateway's PATH sends the account model-list request to a
  # loopback port nothing listens on, so curl itself fails to connect. That
  # `curl` also notes the time of every model-list attempt, cut or not.
  use Tightbeam.E2E.Case, area: "model-list-retry", harnesses: ["codex"]

  alias Tightbeam.E2E
  alias Tightbeam.E2E.Scripted

  # The catalog's lifetime, after which a read refreshes it, and the retry
  # interval after a failure to connect.
  @catalog_ttl_ms 15 * 60_000
  @retry_ms 60_000

  @moduletag timeout: 30 * 60_000
  @wait_ms 180_000
  @listed "e2e-account-model"
  @recovered "e2e-recovered-model"

  @tag stands_in: "OpenAI's account model list and codex login's browser sign-in"
  test "an unreachable model list keeps its models and is retried after a minute", context do
    ctx = journey_ctx(context, &stand_ins!/1)
    {ctx, rows} = walk(ctx, ["J0"])
    script!(ctx, [ctx.leg.model, @listed])

    # A sign-in re-reads the list at once; it now comes from the account.
    sign_in!(ctx)
    assert await(fn -> attempts(ctx) != [] end), failure(ctx, "the sign-in read no model list")
    assert await(fn -> @listed in codex_models(ctx) end), failure(ctx, "#{@listed} not listed")

    # With the provider unreachable, a new sign-in still reads the list at once,
    # and that read fails to connect.
    cut!(ctx)
    seen = length(attempts(ctx))
    sign_in!(ctx)
    assert await(fn -> cut_attempts(ctx, seen) != [] end), failure(ctx, "no read after sign-in")
    [{failed_at, :cut} | _] = Enum.drop(attempts(ctx), seen)

    assert await(fn -> File.read!(ctx.gateway.log_path) =~ ~s|{:probe_failed, 7, "curl: (7)| end),
           failure(ctx, "the failed read was not a connection failure")

    # A sign-in during the retry interval is not held to it.
    restore!(ctx)
    seen = length(attempts(ctx))
    sign_in!(ctx)
    assert await(fn -> length(attempts(ctx)) > seen end), failure(ctx, "no read after sign-in")
    [{signed_in_at, :open} | _] = Enum.drop(attempts(ctx), seen)

    assert signed_in_at - failed_at < @retry_ms,
           "the sign-in waited for the retry interval: #{inspect(attempts(ctx))}"

    assert await(fn -> @listed in codex_models(ctx) end), failure(ctx, "#{@listed} not listed")

    # The provider becomes unreachable and the list ages out. The first read
    # after that tries the provider, fails to connect and keeps the models.
    cut!(ctx)
    wait_until(signed_in_at + @catalog_ttl_ms + 5_000)
    seen = length(attempts(ctx))
    assert @listed in codex_models(ctx)

    assert await(fn -> cut_attempts(ctx, seen) != [] end),
           failure(ctx, "the aged-out read did not retry")

    [{failed_at, :cut}] = Enum.drop(attempts(ctx), seen)

    # Reads in the next minute show the same models and do not try again, even
    # once the provider can be reached.
    reads_before_retry =
      for at <- [5_000, 15_000, 25_000, 35_000, 45_000] do
        wait_until(failed_at + at)
        models = codex_models(ctx)
        assert @listed in models, "a read after the failure lost the models: #{inspect(models)}"
        models
      end

    restore!(ctx)
    script!(ctx, [ctx.leg.model, @listed, @recovered])

    reads_before_retry =
      reads_before_retry ++
        for at <- [50_000, 55_000, @retry_ms - 2_000] do
          wait_until(failed_at + at)
          codex_models(ctx)
        end

    assert Enum.drop(attempts(ctx), seen) == [{failed_at, :cut}],
           "a read retried before the interval: #{inspect(attempts(ctx))}"

    refute Enum.any?(reads_before_retry, &(@recovered in &1)),
           "the list changed before the interval: #{inspect(reads_before_retry)}"

    # After the minute, a read tries again, and the list recovers.
    assert await(fn -> @recovered in codex_models(ctx) end),
           failure(ctx, "the list did not recover after the retry interval")

    [{failed_at, :cut}, {retried_at, :open} | _] = Enum.drop(attempts(ctx), seen)

    assert retried_at - failed_at >= @retry_ms,
           "retried #{retried_at - failed_at} ms after the failure: #{inspect(attempts(ctx))}"

    assert_rows(ctx, rows)
  end

  # The stand-in `curl` and `codex`, first on the gateway's PATH.
  defp stand_ins!(ctx) do
    dir = stand_in_dir(ctx)
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "login.json"), login_json())
    curl = System.find_executable("curl") || flunk("no curl on PATH")
    codex = System.find_executable("codex") || flunk("no codex CLI on PATH")

    File.write!(Path.join(dir, "curl"), """
    #!/bin/sh
    case "$*" in
      *"/backend-api/codex/models"*)
        if [ -e '#{dir}/cut' ]; then
          printf '%s cut\\n' "$(python3 -c 'import time; print(time.time_ns() // 1_000_000)')" >> '#{dir}/attempts'
          for arg do
            shift
            case "$arg" in
              *"/backend-api/codex/models"*) arg="http://127.0.0.1:9/backend-api/codex/models" ;;
            esac
            set -- "$@" "$arg"
          done
        else
          printf '%s open\\n' "$(python3 -c 'import time; print(time.time_ns() // 1_000_000)')" >> '#{dir}/attempts'
        fi
        ;;
    esac
    exec '#{curl}' "$@"
    """)

    # `codex login --device-auth` skips the browser: it prints a code and
    # saves the login the scripted server accepts.
    File.write!(Path.join(dir, "codex"), """
    #!/bin/sh
    if [ "$1" = login ]; then
      echo "Enter this one-time code"
      echo "ABCD-12345"
      umask 077
      cat '#{dir}/login.json' > "$CODEX_HOME/auth.json"
      exit 0
    fi
    exec '#{codex}' "$@"
    """)

    Enum.each(["curl", "codex"], &File.chmod!(Path.join(dir, &1), 0o755))
    [path(ctx)]
  end

  defp stand_in_dir(ctx), do: Path.join(ctx.sandbox.dir, "stand-ins")
  defp path(ctx), do: {"PATH", stand_in_dir(ctx) <> ":" <> System.get_env("PATH", "")}

  defp cut!(ctx), do: File.write!(Path.join(stand_in_dir(ctx), "cut"), "")
  defp restore!(ctx), do: File.rm!(Path.join(stand_in_dir(ctx), "cut"))

  # Every model-list attempt, oldest first: `{epoch ms, :cut | :open}`.
  defp attempts(ctx) do
    case File.read(Path.join(stand_in_dir(ctx), "attempts")) do
      {:ok, text} ->
        for line <- String.split(text, "\n", trim: true) do
          [at, state] = String.split(line, " ")
          {String.to_integer(at), String.to_existing_atom(state)}
        end

      {:error, :enoent} ->
        []
    end
  end

  defp cut_attempts(ctx, seen),
    do: ctx |> attempts() |> Enum.drop(seen) |> Enum.filter(&match?({_, :cut}, &1))

  defp sign_in!(ctx), do: cli!(ctx, ["onboard", "openai"])

  defp script!(ctx, models) do
    Scripted.script!(ctx.sandbox.scripted, %{
      "codex_login" => "working",
      "models" => models,
      "rules" => Tightbeam.ClientE2E.Journeys.fake_model_rules(["J0"]),
      "default" => %{"text" => "OK"}
    })
  end

  defp codex_models(ctx) do
    list = ctx |> cli!(["list"]) |> JSON.decode!()
    for %{"id" => id} <- get_in(list, ["models", E2E.machine(), "codex"]) || [], do: id
  end

  defp wait_until(epoch_ms) do
    left = epoch_ms - System.os_time(:millisecond)
    if left > 0, do: Process.sleep(left)
  end

  # Placeholder bytes in the shape Codex writes for a ChatGPT sign-in, with
  # the access token the scripted server accepts.
  defp login_json do
    {out, 0} =
      System.cmd("python3", [
        "-c",
        "import sys; sys.dont_write_bytecode = True; sys.path.insert(0, sys.argv[1]); " <>
          "import fake_model as f; print(f.id_token(sys.argv[2])); print(f.RENEWED_ACCESS_TOKEN)",
        Path.join(__DIR__, "fake_model"),
        "e2e-account"
      ])

    [id_token, access_token] = String.split(out)

    JSON.encode!(%{
      "auth_mode" => "chatgpt",
      "OPENAI_API_KEY" => nil,
      "tokens" => %{
        "id_token" => id_token,
        "access_token" => access_token,
        "refresh_token" => "e2e-refresh",
        "account_id" => "e2e-account"
      },
      "last_refresh" => DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
    })
  end

  defp await(check, deadline \\ System.monotonic_time(:millisecond) + @wait_ms) do
    cond do
      check.() ->
        true

      System.monotonic_time(:millisecond) >= deadline ->
        false

      true ->
        Process.sleep(1_000)
        await(check, deadline)
    end
  end

  defp failure(ctx, what) do
    "#{what}; model-list attempts #{inspect(attempts(ctx))}; gateway log:\n" <>
      (ctx.gateway.log_path |> File.read!() |> String.slice(-4_000, 4_000))
  end

  defp cli!(ctx, args) do
    {out, code} =
      System.cmd(
        Path.join(ctx.base_dir, "bin/tightbeam"),
        args ++ ["--as-user", ctx.client.user_id],
        cd: ctx.sandbox.dir,
        env: [
          {"HOME", ctx.sandbox.home},
          {"TMPDIR", ctx.sandbox.tmp},
          {"TIGHTBEAM_BASE_DIR", ctx.base_dir},
          path(ctx)
        ]
      )

    assert code == 0, "tightbeam #{Enum.join(args, " ")} exited #{code}: #{out}"
    out
  end
end

defmodule Tightbeam.E2E.OpenCodeUnreachableModelListTest do
  # A local provider OpenCode reads its model list from stops answering. The
  # failed read is a real refused connection: the provider is a small server in
  # this test, which closes its port once the sign-in has checked it. Reads in
  # the next minute do not try again; after the minute one does, and the list
  # recovers.
  use Tightbeam.E2E.Case, area: "model-list-retry", legs: :none

  import Tightbeam.E2E.OpenCode

  alias Tightbeam.E2E

  @moduletag timeout: 15 * 60_000
  @moduletag stands_in: "a local OpenAI-compatible provider"

  @retry_ms 60_000

  test "an unreachable local provider's model list is retried after a minute", context do
    gw = boot!(context, local: false)
    provider = start_provider!(["e2e-local"])
    endpoint = "http://127.0.0.1:#{provider.port}/v1"

    # The sign-in checks the provider, which then closes its port: the first
    # model-list read, which the sign-in starts, cannot connect. (With models
    # from an earlier read OpenCode would keep listing those instead.)
    accept_once!(provider)
    cli!(gw, ["onboard", "local-openai", "--name", "edge", "--endpoint", endpoint])
    cut_at = await_closed!(provider)

    assert await(fn ->
             catalog_lines(gw) =~ ~r/opencode on .* refresh degraded: .*ECONNREFUSED/
           end),
           "OpenCode's read after sign-in did not fail to connect:\n#{catalog_lines(gw)}"

    open!(provider, ["e2e-local"])

    # Reads in the minute after the failure do not try again.
    before_retry =
      for at <- [10_000, 20_000, 30_000, 40_000, 50_000, @retry_ms - 3_000] do
        wait_until(cut_at + at)
        models(gw)
      end

    assert list_requests(provider, cut_at) == [],
           "a read retried before the interval: #{inspect(list_requests(provider, cut_at))}\n#{catalog_lines(gw)}"

    refute Enum.any?(before_retry, fn ids -> Enum.any?(ids, &(&1 =~ "e2e-local")) end),
           "listed before any read succeeded: #{inspect(before_retry)}"

    # After it, a read tries again and the list recovers.
    assert await(fn -> listed?(gw, "e2e-local") end, 120_000),
           "the list did not recover: #{inspect(list_requests(provider, cut_at))}\n#{catalog_lines(gw)}"

    [retried_at | _] = list_requests(provider, cut_at)

    assert retried_at - cut_at >= @retry_ms,
           "retried #{retried_at - cut_at} ms after the failure"
  end

  # The gateway's model-catalog log lines.
  defp catalog_lines(gw) do
    gw.gateway.log_path
    |> File.read!()
    |> String.split("\n")
    |> Enum.filter(&(&1 =~ "model catalog"))
    |> Enum.join("\n")
  end

  defp models(gw) do
    list = gw |> cli!(["list"]) |> json!()
    for %{"id" => id} <- get_in(list, ["models", E2E.machine(), "opencode"]) || [], do: id
  end

  defp listed?(gw, model), do: Enum.any?(models(gw), &(&1 =~ model))

  defp wait_until(epoch_ms) do
    left = epoch_ms - System.os_time(:millisecond)
    if left > 0, do: Process.sleep(left)
  end

  # An OpenAI-compatible model list on a loopback port. It notes the time of
  # every request. Closed, its port refuses connections.
  defp start_provider!(models) do
    {:ok, state} =
      Agent.start_link(fn -> %{models: models, requests: [], listener: nil, closed_at: nil} end)

    {:ok, socket} =
      :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, reuseaddr: true, active: false])

    {:ok, port} = :inet.port(socket)
    provider = %{state: state, port: port}
    serve(provider, socket, :always)
    on_exit(fn -> close(provider) end)
    provider
  end

  defp open!(provider, models) do
    Agent.update(provider.state, &%{&1 | models: models})

    {:ok, socket} =
      :gen_tcp.listen(provider.port, [:binary, ip: {127, 0, 0, 1}, reuseaddr: true, active: false])

    serve(provider, socket, :always)
  end

  # The next connection is served, and the port closes as it is accepted.
  defp accept_once!(provider), do: send(Agent.get(provider.state, & &1.listener), :once)

  defp await_closed!(provider) do
    assert await(fn -> Agent.get(provider.state, & &1.closed_at) != nil end),
           "the sign-in did not check the provider"

    Agent.get(provider.state, & &1.closed_at)
  end

  defp close(provider) do
    if Process.alive?(provider.state) do
      case Agent.get(provider.state, & &1.listener) do
        pid when is_pid(pid) -> Process.exit(pid, :kill)
        _ -> :ok
      end
    end
  catch
    :exit, _ -> :ok
  end

  # The model-list requests made after `since`, oldest first.
  defp list_requests(provider, since) do
    provider.state |> Agent.get(& &1.requests) |> Enum.reverse() |> Enum.filter(&(&1 > since))
  end

  defp serve(provider, socket, mode) do
    pid = spawn(fn -> accept_loop(provider, socket, mode) end)
    :ok = :gen_tcp.controlling_process(socket, pid)
    Agent.update(provider.state, &%{&1 | listener: pid, closed_at: nil})
  end

  defp accept_loop(provider, socket, mode) do
    mode =
      receive do
        :once -> :once
      after
        0 -> mode
      end

    case :gen_tcp.accept(socket, 200) do
      {:error, :timeout} ->
        accept_loop(provider, socket, mode)

      {:ok, conn} ->
        if mode == :once do
          :gen_tcp.close(socket)
          now = System.os_time(:millisecond)
          Agent.update(provider.state, &%{&1 | listener: nil, closed_at: now})
          answer(provider, conn, false)
        else
          spawn(fn -> answer(provider, conn, true) end)
          accept_loop(provider, socket, mode)
        end
    end
  end

  defp answer(provider, conn, record?) do
    {:ok, request} = read_head(conn, "")

    if record? and request =~ ~r{^GET \S*/models},
      do:
        Agent.update(
          provider.state,
          &%{&1 | requests: [System.os_time(:millisecond) | &1.requests]}
        )

    data =
      for id <- Agent.get(provider.state, & &1.models),
          do: %{"id" => id, "object" => "model", "created" => 1_767_225_600, "owned_by" => "e2e"}

    body = JSON.encode!(%{"object" => "list", "data" => data})

    :gen_tcp.send(
      conn,
      "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: " <>
        "#{byte_size(body)}\r\nconnection: close\r\n\r\n" <> body
    )

    :gen_tcp.close(conn)
  end

  defp read_head(conn, acc) do
    if String.contains?(acc, "\r\n\r\n") do
      {:ok, acc}
    else
      case :gen_tcp.recv(conn, 0, 10_000) do
        {:ok, data} -> read_head(conn, acc <> data)
        error -> error
      end
    end
  end
end
