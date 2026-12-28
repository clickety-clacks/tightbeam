defmodule Tightbeam.E2E.Case do
  @moduledoc """
  Shared setup for e2e tests: one sandbox per test, an enrolled sim client, and
  the client_e2e journeys as the oracles.

      use Tightbeam.E2E.Case, area: "wakes"

  runs the module once per harness leg (ExUnit `parameterize`) whose model
  source is `scripted` (the default) or, with `source: "real"`, once per real
  signed-in leg. Focused live modules use `real_selection_parameters/2`. It tags every test with its area, and gives each test `journey_ctx/1` and `assert_rows/2`.

      use Tightbeam.E2E.Case, area: "converse", harnesses: ["claude"]

  runs the module only on the named harnesses' legs, for a test of one
  harness's own behaviour.

      use Tightbeam.E2E.Case, area: "harklight", legs: :none

  runs the module once, without a harness leg, for an area whose tests
  bring their own model and need no harness CLI. Such an area runs even when
  no harness leg can.
  A journey row that is not `:pass` (or `:manual`, which is verdict-neutral)
  fails the test; an `:incomplete` row fails it too, because a step that was
  not driven to a verdict was not shown to work.
  """

  alias Tightbeam.ClientE2E.{Scorecard, SimClient}
  alias Tightbeam.E2E
  alias Tightbeam.E2E.Sandbox

  defmacro __using__(opts) do
    area = Keyword.fetch!(opts, :area)
    source = Keyword.get(opts, :source, "scripted")
    async = Keyword.get(opts, :async, true)
    harnesses = Keyword.get(opts, :harnesses)

    case Keyword.get(opts, :legs) do
      :none ->
        quote do
          use ExUnit.Case, async: unquote(async)
          @moduletag area: unquote(area)
        end

      nil ->
        quote do
          use ExUnit.Case,
            async: true,
            parameterize: Tightbeam.E2E.leg_parameters(unquote(source), unquote(harnesses))

          import Tightbeam.E2E.Case
          @moduletag area: unquote(area)
        end
    end
  end

  @default_turn_wait_ms 180_000
  @default_settle_ms 2_500

  @doc """
  Starts the test's sandbox and enrolls a fresh sim client with its gateway,
  returning the journey context `Tightbeam.ClientE2E.Journeys` walks.

  `prepare` runs before the gateway's first start, for a test that changes what
  that start finds. It gets the context's `:base_dir`, `:leg` and `:sandbox`, and
  returns gateway environment variables to add. `opts` go to `Sandbox.start!/3`.
  """
  def journey_ctx(context, prepare \\ fn _ctx -> [] end, opts \\ []) do
    sandbox = Sandbox.start!(context, &prepare.(sandbox_ctx(&1)), opts)
    {:ok, %{token: token}} = Sandbox.pair(sandbox)
    {:ok, _main_key} = SimClient.seed_main("127.0.0.1", sandbox.port, token)
    {:ok, cli_token} = Tightbeam.ClientE2E.Substrate.cli_token(sandbox.base)

    {:ok, client} =
      SimClient.connect("127.0.0.1", sandbox.port, token,
        device_id: sandbox.device_id,
        cli_token: cli_token
      )

    Map.merge(sandbox_ctx(sandbox), %{
      host: "127.0.0.1",
      port: sandbox.port,
      client: client,
      main_key: nil,
      gateway: sandbox.gateway,
      turn_wait_ms: @default_turn_wait_ms,
      settle_ms: @default_settle_ms
    })
  end

  defp sandbox_ctx(%{harness: harness} = sandbox) do
    %{
      base_dir: sandbox.base,
      leg: %{
        harness: harness.name,
        host: E2E.machine(),
        model: harness.model,
        source: sandbox.source
      },
      sandbox: sandbox
    }
  end

  @doc """
  Walks the given journeys in order (J0 first: it checks enrollment and finds Main) and
  returns the context and every row. Keeps the sandbox's gateway handle
  current, because J7 replaces the gateway. `script` is added to the scripted
  model server's script for these journeys.
  """
  def walk(ctx, ids, script \\ %{}) do
    Tightbeam.E2E.ModelSource.script!(
      ctx.sandbox.scripted,
      Map.merge(script, %{
        "rules" => Tightbeam.ClientE2E.Journeys.fake_model_rules(ids),
        "default" => %{"text" => "OK"}
      })
    )

    Enum.reduce(ids, {ctx, []}, fn id, {ctx, rows} ->
      {ctx, new_rows} = Tightbeam.ClientE2E.Journeys.run(ctx, id)
      ctx = track_gateway(ctx)
      {ctx, rows ++ List.wrap(new_rows)}
    end)
  end

  @doc "Records `ctx.gateway` as the sandbox's current gateway."
  def track_gateway(%{gateway: gateway, sandbox: sandbox} = ctx) when not is_nil(gateway) do
    %{ctx | sandbox: Sandbox.put_gateway(sandbox, gateway)}
  end

  def track_gateway(ctx), do: ctx

  @doc """
  Writes the rows next to the sandbox (kept as evidence on failure) and fails
  the test unless every row passed.
  """
  def assert_rows(ctx, rows) do
    File.write!(
      Path.join(ctx.sandbox.dir, "rows.txt"),
      Enum.map_join(rows, "\n", &row_line/1) <> "\n"
    )

    bad = Enum.reject(rows, &(&1.status in [:pass, :manual]))

    if rows == [] do
      ExUnit.Assertions.flunk("no journey rows were produced")
    end

    if bad != [] do
      ExUnit.Assertions.flunk(Enum.map_join(bad, "\n", &row_line/1))
    end

    _ = SimClient.disconnect(ctx.client)
    :ok
  end

  defp row_line(%Scorecard.Row{} = row) do
    "#{row.journey || "-"} step #{row.step} #{row.label}: #{row.status}" <>
      if(row.note, do: " — #{row.note}", else: "")
  end
end
