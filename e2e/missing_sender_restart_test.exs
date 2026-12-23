defmodule Tightbeam.E2E.MissingSenderRestartTest do
  # Every start fills in the sender of a human message stored without one. The
  # search for such messages uses its own index, so a start with none to
  # repair does not read the message history.
  use Tightbeam.E2E.Case, area: "restart-recovery"

  alias Tightbeam.ClientE2E.{Journeys, SimClient, Substrate}
  alias Tightbeam.E2E.Sandbox

  @human "role='user' AND messageType IS NULL"
  @missing "SELECT id FROM messages WHERE #{@human} AND sender IS NULL ORDER BY seq"

  test "a start with no missing sender repairs nothing, and the next one repairs a new one",
       context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0"])

    {ctx, turn} =
      Journeys.turn_completes(ctx, ctx.main_key, "say BEFORE", "1", "turn", "sender-repair")

    db = Path.join(ctx.base_dir, "state.db")
    senders = senders(ctx)
    assert senders != [] and Enum.all?(senders, &is_binary(&1["sender"])), inspect(senders)

    ctx = restart(ctx, fn -> :ok end)
    assert senders(ctx) == senders
    refute gateway_log(ctx) =~ "stored human message sender repair"

    # sqlite3 prints a query plan as text, also with -json.
    {plan, 0} =
      System.cmd("sqlite3", [db, "EXPLAIN QUERY PLAN " <> @missing], stderr_to_stdout: true)

    assert plan =~ "messages_missing_human_sender", plan

    %{"id" => id} = List.last(senders)

    ctx =
      restart(ctx, fn ->
        {"", 0} =
          System.cmd("sqlite3", [db, "UPDATE messages SET sender=NULL WHERE id='#{id}'"],
            stderr_to_stdout: true
          )

        assert [%{"id" => ^id}] = Substrate.query(ctx.base_dir, @missing)
        :ok
      end)

    assert senders(ctx) == senders
    assert Substrate.query(ctx.base_dir, @missing) == []
    assert gateway_log(ctx) =~ "stored human message sender repair turn=1 wake=0 owner=0"
    assert_rows(ctx, rows ++ [turn])
  end

  defp restart(ctx, while_stopped) do
    client = SimClient.disconnect(ctx.client)
    {:ok, sandbox} = Sandbox.restart(ctx.sandbox, while_stopped)
    {:ok, client} = SimClient.reconnect(client)
    %{ctx | client: client, gateway: sandbox.gateway, sandbox: sandbox}
  end

  defp senders(ctx),
    do:
      Substrate.query(
        ctx.base_dir,
        "SELECT id, sender FROM messages WHERE #{@human} ORDER BY seq"
      )

  defp gateway_log(ctx), do: File.read!(ctx.gateway.log_path)
end
