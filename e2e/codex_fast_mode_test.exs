defmodule Tightbeam.E2E.CodexFastModeTest do
  # Fast mode on a Codex session: what the client turns on is what the real
  # Codex adapter accepts, what the session status reads back, and the speed
  # Codex asks the model for.
  use Tightbeam.E2E.Case, area: "converse", harnesses: ["codex"]

  alias Tightbeam.ClientE2E.{Journeys, SimClient}
  alias Tightbeam.E2E
  alias Tightbeam.E2E.{Sandbox, Scripted}

  test "Fast turns on and off and reads back", context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0"])

    {ctx, first} = turn(ctx, "F1")
    assert fast(ctx) == "off"
    assert requested_speed(ctx) == nil

    set_fast!(ctx, "on")
    assert fast(ctx) == "on"
    {ctx, fast_turn} = turn(ctx, "F2")
    assert fast(ctx) == "on"
    assert requested_speed(ctx) == "priority"

    set_fast!(ctx, "off")
    assert fast(ctx) == "off"
    {ctx, off_turn} = turn(ctx, "F3")
    assert requested_speed(ctx) == nil

    assert_rows(ctx, rows ++ [first, fast_turn, off_turn])
  end

  # None of the engine's built-in models offers Ultrafast, so the engine's own
  # model list is given back to it with that speed added.
  @tag stands_in: "a Codex model that offers Ultrafast"
  test "a session on Ultrafast shows Fast on", context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0"])
    client = SimClient.disconnect(ctx.client)
    {:ok, sandbox} = Sandbox.restart(ctx.sandbox, fn -> start_on_ultrafast(ctx) end)
    {:ok, client} = SimClient.reconnect(client)
    ctx = %{ctx | client: client, gateway: sandbox.gateway, sandbox: sandbox}

    {ctx, ultrafast_turn} = turn(ctx, "U1")
    assert requested_speed(ctx) == "ultrafast"
    assert fast(ctx) == "on"

    set_fast!(ctx, "off")
    assert fast(ctx) == "off"

    set_fast!(ctx, "on")
    {ctx, fast_turn} = turn(ctx, "U2")
    assert fast(ctx) == "on"
    assert requested_speed(ctx) == "priority"

    assert_rows(ctx, rows ++ [ultrafast_turn, fast_turn])
  end

  defp turn(ctx, step) do
    Journeys.turn_completes(ctx, ctx.main_key, "say #{step}", step, "turn #{step}", "converse")
  end

  defp set_fast!(ctx, value) do
    {status, body} =
      SimClient.post_json(ctx.client, "/api/session-control", %{
        sessionKey: ctx.main_key,
        action: "set_fast_mode",
        fastMode: value
      })

    assert status == 200, "turning Fast #{value} was refused (#{status}): #{inspect(body)}"
  end

  defp fast(ctx) do
    {200, status} =
      SimClient.get(ctx.client, "/api/session-status", [{"sessionKey", ctx.main_key}])

    assert get_in(status, ["capabilities", "setFastMode", "supported"]) == true
    get_in(status, ["display", "fastMode"])
  end

  # The speed in the last turn request Codex sent the model.
  defp requested_speed(ctx) do
    ctx.sandbox.scripted
    |> Scripted.requests()
    |> Enum.filter(&(&1["api"] == "responses"))
    |> List.last()
    |> Map.get("service_tier")
  end

  defp start_on_ultrafast(ctx) do
    home = Path.join([ctx.base_dir, "homes", E2E.machine(), "codex"])
    codex = Path.join(ctx.base_dir, "adapters/node_modules/.bin/codex")

    {catalog, 0} =
      System.cmd(codex, ["debug", "models", "--bundled"],
        env: [{"HOME", ctx.sandbox.home}, {"CODEX_HOME", home}]
      )

    ultrafast = %{"id" => "ultrafast", "name" => "Ultrafast", "description" => "Fastest"}

    catalog =
      update_in(JSON.decode!(catalog), ["models", Access.all()], fn model ->
        Map.update(model, "service_tiers", [ultrafast], &(&1 ++ [ultrafast]))
      end)

    path = Path.join(ctx.sandbox.dir, "models-with-ultrafast.json")
    File.write!(path, JSON.encode!(catalog))

    config = Path.join(home, "config.toml")

    File.write!(
      config,
      ~s(service_tier = "ultrafast"\nmodel_catalog_json = "#{path}"\n) <> File.read!(config)
    )

    :ok
  end
end
