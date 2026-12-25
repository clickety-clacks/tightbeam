defmodule Tightbeam.E2E.Recorder do
  @moduledoc """
  ExUnit formatter that records every finished test for `e2e-result.json`.

  On a failed test it keeps the evidence (the gateway log, other logs under
  the base, a copy of `state.db`, the journey rows, the teardown note and any
  file the test wrote under the sandbox's `evidence/` directory) in
  `OUT/evidence/<test>/`. Credential homes and adapters are never copied. The
  sandbox directory is then removed, pass or fail.
  """

  use GenServer

  alias Tightbeam.E2E.Sandbox

  @table :tightbeam_e2e_results

  def init_table, do: :ets.new(@table, [:named_table, :public, :ordered_set])

  @doc """
  Records one extra result row, for a test that proves several checks in one
  process (the Harklight area records one row per compatibility operation).
  `row` carries the same keys as a recorded test.
  """
  def record(row) when is_map(row) do
    :ets.insert(@table, {{:extra, System.unique_integer([:monotonic])}, row})
    :ok
  end

  @doc "Every recorded test, in finish order."
  def results, do: @table |> :ets.tab2list() |> Enum.map(&elem(&1, 1))

  @impl true
  def init(_opts), do: {:ok, %{out: Tightbeam.E2E.config().out_dir, seq: 0}}

  @impl true
  def handle_cast({:test_finished, %ExUnit.Test{} = test}, state) do
    harness = test.parameters[:harness]
    source = test.parameters[:source]
    key = Sandbox.key(test.module, test.name, harness, source)
    sandbox = Sandbox.lookup(key)

    # A test that records its own per-check rows (`@moduletag per_check:
    # "<run>"`, rows carrying `run: "<run>"`) is not recorded again as a whole,
    # unless it failed without a failing row of its own: it timed out, or died
    # before the rows were written. Then one failed row stands for the run.
    per_check = test.tags[:per_check]

    {status, reason} =
      case test.state do
        {:invalid, module} ->
          {"fail", "setup_all failed in #{inspect(module.name)}"}

        {:failed, failures} when is_binary(per_check) ->
          if run_failure_recorded?(per_check),
            do: {nil, nil},
            else: {"fail", failure_text(test, failures)}

        nil when is_binary(per_check) ->
          {nil, nil}

        nil ->
          {"pass", nil}

        {:failed, failures} ->
          {"fail", failure_text(test, failures)}

        {:skipped, why} ->
          {"not_run", "skipped: #{why}"}

        {:excluded, _} ->
          {nil, nil}
      end

    evidence =
      cond do
        is_nil(status) -> nil
        status == "fail" and sandbox -> keep_evidence(sandbox, state.out)
        true -> nil
      end

    if sandbox, do: File.rm_rf(sandbox.dir)

    if status do
      record = %{
        id: (sandbox && sandbox.slug) || Sandbox.slug(test.module, test.name, harness, source),
        name: test.name |> to_string() |> String.replace_prefix("test ", ""),
        area: test.tags[:area],
        harness: harness,
        model_source: source,
        status: status,
        duration_ms: div(test.time, 1000),
        reason: reason,
        reason_short: short_reason(test.state),
        evidence: evidence
      }

      :ets.insert(@table, {state.seq, record})
    end

    {:noreply, %{state | seq: state.seq + 1}}
  end

  def handle_cast(_event, state), do: {:noreply, state}

  defp run_failure_recorded?(run) do
    @table
    |> :ets.tab2list()
    |> Enum.any?(fn {_, row} -> row[:run] == run and row.status in ["fail", "not_run"] end)
  end

  # The failure's own message, without ExUnit's test header and stack.
  defp short_reason({:failed, [{_kind, %ExUnit.AssertionError{message: message}, _} | _]}),
    do: message |> String.split("\n") |> hd()

  defp short_reason({:failed, [{:error, error, _} | _]}) when is_exception(error),
    do: error |> Exception.message() |> String.split("\n") |> hd()

  defp short_reason({:failed, [{kind, reason, _} | _]}), do: "#{kind}: #{inspect(reason)}"
  defp short_reason({:invalid, _}), do: "setup_all failed"
  defp short_reason(_), do: nil

  defp failure_text(test, failures) do
    test
    |> ExUnit.Formatter.format_test_failure(failures, 1, 100, fn _, msg -> msg end)
    |> String.slice(0, 4000)
  end

  defp keep_evidence(sandbox, out) do
    rel = Path.join("evidence", sandbox.slug)
    dest = Path.join(out, rel)
    File.mkdir_p!(dest)

    # The scripted model component's request and egress logs.
    for path <- sandbox.logs, File.regular?(path) do
      File.cp!(path, Path.join(dest, Path.basename(path)))
    end

    for name <- ~w(rows.txt teardown.txt) do
      src = Path.join(sandbox.dir, name)
      if File.regular?(src), do: File.cp!(src, Path.join(dest, name))
    end

    # Files the test itself wrote for evidence, under `<sandbox>/evidence/`.
    for path <- Path.wildcard(Path.join([sandbox.dir, "evidence", "*"])), File.regular?(path) do
      File.cp!(path, Path.join(dest, Path.basename(path)))
    end

    base = sandbox.base

    # Logs anywhere in the base except credential homes and adapters.
    for path <- Path.wildcard(Path.join(base, "**/*.log")),
        rel_path = Path.relative_to(path, base),
        not String.starts_with?(rel_path, ["homes/", "adapters/", "bin/"]) do
      target = Path.join([dest, "base", rel_path])
      File.mkdir_p!(Path.dirname(target))
      File.cp!(path, target)
    end

    # A consistent copy of the database, via sqlite3's own backup.
    db = Path.join(base, "state.db")

    if File.regular?(db) do
      System.cmd("sqlite3", [db, ".backup '#{Path.join(dest, "state.db")}'"],
        stderr_to_stdout: true
      )
    end

    rel
  rescue
    error -> "evidence copy failed: #{Exception.message(error)}"
  end
end
