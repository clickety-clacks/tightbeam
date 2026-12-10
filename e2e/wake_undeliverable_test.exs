defmodule Tightbeam.E2E.UnknownHarnessWakeTest do
  # A store can hold a session whose harness this build does not register
  # (a store first written by a build with another harness). A wake to that
  # session must not stall its notice drain: the drain reports the wake
  # undeliverable to its sender, as it does for any notice the recipient
  # cannot take.
  use Tightbeam.E2E.Case, area: "wakes"

  alias Tightbeam.ClientE2E.{SimClient, Substrate}
  alias Tightbeam.E2E.Sandbox

  @tag stands_in: "a stored session whose harness the build does not register"
  test "a wake to a session with an unregistered harness is reported undeliverable",
       context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0"])

    {status, created} =
      SimClient.post_json(ctx.client, "/api/streams", %{
        "displayName" => "Unregistered harness",
        "idempotencyKey" => "e2e-unknown-harness-#{System.unique_integer([:positive])}"
      })

    target = get_in(created, ["stream", "sessionKey"]) || created["sessionKey"]
    assert status in [200, 201] and is_binary(target), "stream create: #{status} #{inspect(created)}"

    client = SimClient.disconnect(ctx.client)

    relabel = fn ->
      path = Path.join(ctx.base_dir, "state.db")

      sql =
        "UPDATE sessions SET harness='e2e-unregistered' WHERE sessionKey='#{target}';"

      case System.cmd("sqlite3", [path, sql], stderr_to_stdout: true) do
        {_, 0} -> :ok
        {out, code} -> {:error, {:relabel_failed, code, out}}
      end
    end

    {:ok, sandbox} = Sandbox.restart(ctx.sandbox, relabel)

    {:ok, client} =
      SimClient.connect(ctx.host, ctx.port, client.token,
        device_id: client.device_id,
        timeout: 30_000
      )

    ctx = %{ctx | client: client, gateway: sandbox.gateway, sandbox: sandbox}

    assert [%{"harness" => "e2e-unregistered"}] =
             Substrate.query(
               ctx.base_dir,
               "SELECT harness FROM sessions WHERE sessionKey='#{target}'"
             )

    {:ok, token} = Substrate.cli_token(ctx.base_dir)

    {200, response} =
      SimClient.post_json_as(ctx.client, token, "/agent/dispatch", %{
        "verb" => "wake",
        "sessionKey" => target,
        "asUser" => ctx.client.user_id,
        "params" => %{"prompt" => "are you there?"}
      })

    result = response["result"] || response
    wake_id = result["wakeId"] || get_in(result, ["result", "wakeId"])
    assert is_binary(wake_id), "wake dispatch returned #{inspect(response)}"

    sender_notice = "wake-undeliverable:#{wake_id}"

    outcome =
      await(60_000, fn ->
        wake = Substrate.query(ctx.base_dir, "SELECT state FROM wakes WHERE wakeId='#{wake_id}'")

        notice =
          Substrate.query(
            ctx.base_dir,
            "SELECT sessionKey, content FROM messages WHERE clientMessageId='#{sender_notice}'"
          )

        case {wake, notice} do
          {[%{"state" => state}], [msg]} when state != "pending" -> {state, msg}
          _ -> nil
        end
      end)

    log = File.read!(ctx.gateway.log_path)

    File.write!(
      Path.join(ctx.sandbox.dir, "unknown-harness.txt"),
      "target=#{target}\nwake=#{wake_id}\noutcome=#{inspect(outcome)}\n"
    )

    refute log =~ "notice session drain refused recipient=#{target}",
           "the recipient's notice drain errored instead of disposing of the wake"

    assert {state, %{"sessionKey" => notified, "content" => content}} = outcome,
           "wake #{wake_id} was neither delivered nor reported undeliverable within 60s"

    assert state == "canceled", "wake state #{state}"
    assert notified == ctx.main_key
    assert content =~ "could not be delivered"
    assert Substrate.turns_for_session(ctx.base_dir, target) == []

    assert_rows(ctx, rows)
  end

  defp await(timeout_ms, fun) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms

    Stream.repeatedly(fn ->
      case fun.() do
        nil ->
          if System.monotonic_time(:millisecond) > deadline,
            do: :timeout,
            else: Process.sleep(500) && nil

        value ->
          value
      end
    end)
    |> Enum.find(& &1)
    |> case do
      :timeout -> nil
      value -> value
    end
  end
end
