# The e2e harness driver. Run it through scripts/e2e.sh, which prepares the
# environment; see docs/E2E.md.
#
#   mix run --no-start e2e/run.exs --package <src> --select <sel> [--change BASE..HEAD]
#       [--area a,b] [--jobs N] [--out DIR]
#
# Exit status: 0 passed, 1 a test failed, 2 refused (bad arguments or package
# intake), 3 not a pass with nothing failed: nothing ran, or a `full` run
# skipped a leg for a reason other than a missing real credential.

Code.require_file("../test/support/load_client_e2e.exs", __DIR__)

e2e_root = __DIR__

# The harness's own support, plus the scripted model component's helper
# (e2e/sandbox) when it is part of the checkout.
{:ok, _modules, _warnings} =
  Kernel.ParallelCompiler.compile(
    Path.wildcard(Path.join(e2e_root, "support/*.ex")) ++
      Path.wildcard(Path.join(e2e_root, "sandbox/*.ex")),
    return_diagnostics: true
  )

defmodule Tightbeam.E2E.Runner do
  alias Tightbeam.E2E
  alias Tightbeam.E2E.{Harnesses, ModelSource, Package, Recorder, Results, Sandbox, Select}

  @switches [
    package: :string,
    select: :string,
    change: :string,
    area: :string,
    jobs: :integer,
    out: :string
  ]

  def main(argv, e2e_root) do
    started_at = DateTime.utc_now() |> DateTime.to_iso8601()
    repo_root = Path.expand("..", e2e_root)

    {opts, rest, invalid} = OptionParser.parse(argv, strict: @switches)

    if rest != [] or invalid != [] or is_nil(opts[:package]) or is_nil(opts[:select]) do
      usage(
        "usage: scripts/e2e.sh --package <candidate:RUN_ID|tag:vX.Y.Z+N|file:PATH.tgz|build:GIT_SHA> " <>
          "--select <full|major|flag:NAME|targeted|real:codex:steer-current-turn|real:claude:smoke|real:claude:first-run|real:claude:current-models|real:opencode-anthropic:restart> [--change BASE..HEAD] [--area a,b] [--jobs N] [--out DIR]" <>
          if(invalid != [] or rest != [],
            do: " (unrecognized: #{inspect(invalid ++ rest)})",
            else: ""
          )
      )
    end

    run_id = "#{System.os_time(:second)}-#{System.unique_integer([:positive])}"
    out_dir = Path.expand(opts[:out] || Path.join(repo_root, "_build/e2e/#{run_id}"))

    scratch =
      System.get_env("TB_E2E_SCRATCH") || System.get_env("RUNNER_TEMP") || System.tmp_dir!()

    # scripts/e2e.sh creates the run root, so it can stop what is left under it
    # if the run is interrupted.
    run_root =
      System.get_env("TB_E2E_RUN_ROOT") || Path.join(Path.expand(scratch), "e2e-#{run_id}")

    File.mkdir_p!(run_root)
    File.chmod!(run_root, 0o700)
    File.mkdir_p!(out_dir)

    code =
      try do
        run(opts, repo_root, e2e_root, out_dir, run_root, started_at)
      catch
        {:refuse, message} ->
          IO.puts(:stderr, "e2e: " <> message)
          2
      after
        File.rm_rf(run_root)
      end

    System.halt(code)
  end

  defp run(opts, repo_root, e2e_root, out_dir, run_root, started_at) do
    areas_flag =
      opts[:area] |> to_string() |> String.split(",", trim: true) |> Enum.map(&String.trim/1)

    test_files = Path.wildcard(Path.join(e2e_root, "*_test.exs"))
    tested_areas = tested_areas(test_files)
    leg_free_areas = leg_free_areas(test_files)

    package =
      try do
        Package.resolve!(opts[:package], run_root, repo_root, out_dir)
      rescue
        error -> refuse("package intake refused: #{Exception.message(error)}")
      end

    IO.puts(
      "e2e: package #{package.source} #{Path.basename(package.tarball)} sha256 #{package.sha256}"
    )

    selection =
      try do
        Select.resolve!(
          [select: opts[:select], change: opts[:change], area: areas_flag],
          repo_root,
          package,
          tested_areas
        )
      rescue
        error -> refuse("selection refused: #{Exception.message(error)}")
      end

    for m <- selection.manual do
      IO.puts(
        "e2e: NEEDS A REAL SIGNED-IN #{String.upcase(m.harness)} TEST: #{Enum.join(m.files, ", ")}"
      )
    end

    IO.puts("e2e: selection #{selection.kind} areas #{Enum.join(selection.areas, ",")}")

    # A focused real-provider selection prepares and runs its one harness's leg alone.
    harnesses =
      if selection.kind == "real",
        do: Enum.filter(Harnesses.resolve(), &(&1.name == selection.real_harness)),
        else: Enum.reject(Harnesses.resolve(), &(&1.name == "opencode-anthropic"))

    # Scripted legs are the default for every area. Real signed-in legs run
    # in `full` or a focused explicit `real:` selection.
    # Antigravity has only the real leg.
    scripted_names =
      if selection.kind == "real",
        do: [],
        else: for(h <- harnesses, h.available == :ok, Harnesses.scripted?(h.name), do: h.name)

    scripted =
      if scripted_names != [],
        do:
          ModelSource.prepare(%{
            package_dir: package.dir,
            run_root: run_root,
            machine: E2E.machine(),
            harnesses: scripted_names,
            npm_cache: Path.join(run_root, "npm-cache")
          }),
        else: {:not_run, "no harness available"}

    previous =
      previous_release(package, selection, scripted, harnesses, run_root, out_dir, repo_root)

    legs =
      for h <- harnesses,
          source <- ["scripted", "real"],
          (source == "scripted" and Harnesses.scripted?(h.name) and selection.kind != "real") or
            (source == "real" and selection.kind in ["full", "real"]) do
        status =
          with :ok <- h.available,
               :ok <- leg_ready(source, h, scripted, run_root, selection) do
            :run
          end

        case status do
          :run ->
            %{harness: h.name, source: source, status: :run, reason: nil, no_credential: false}

          {:not_run, reason, :no_credential} ->
            %{
              harness: h.name,
              source: source,
              status: :not_run,
              reason: reason,
              no_credential: true
            }

          {:not_run, reason} ->
            %{
              harness: h.name,
              source: source,
              status: :not_run,
              reason: reason,
              no_credential: false
            }

          {:error, reason} ->
            %{
              harness: h.name,
              source: source,
              status: :error,
              reason: reason,
              no_credential: false
            }
        end
      end

    harnesses =
      Enum.map(harnesses, fn h ->
        real =
          Enum.find(legs, &(&1.harness == h.name and &1.source == "real" and &1.status == :run))

        if real, do: %{h | kind: Harnesses.kind(h)}, else: h
      end)

    for leg <- legs do
      h = Enum.find(harnesses, &(&1.name == leg.harness))

      IO.puts(
        "e2e: #{leg.harness} (#{h.cli_version || "absent"}) #{leg.source}: #{leg.status}" <>
          if(leg.reason, do: " — " <> leg.reason, else: "")
      )
    end

    config = %{
      package: package,
      selection: selection,
      harnesses: harnesses,
      legs: legs,
      scripted: scripted_descriptor(scripted),
      run_root: run_root,
      out_dir: out_dir,
      host: host(),
      checkout_commit: git(repo_root, ["rev-parse", "HEAD"]),
      github_run: github_run(),
      leg_free_areas: leg_free_areas,
      previous: previous,
      warnings: []
    }

    E2E.put_config(config)
    Sandbox.init_registry()
    Recorder.init_table()

    # Leg-free areas (`legs: :none`) bring their own model and run whether or
    # not any harness leg can.
    runnable? =
      Enum.any?(legs, &(&1.status == :run)) or
        (selection.kind != "real" and Enum.any?(selection.areas, &(&1 in leg_free_areas)))

    if runnable? and selection.areas != [] do
      jobs = opts[:jobs] || max(1, div(System.schedulers_online(), 4))

      ExUnit.start(
        autorun: false,
        max_cases: jobs,
        timeout: 45 * 60_000,
        exclude: [:test],
        # The real-provider selection runs only the modules tagged for it.
        include:
          if(selection.kind == "real",
            do: [real_selection: selection.real],
            else: Enum.map(selection.areas, &{:area, &1})
          ),
        formatters: [ExUnit.CLIFormatter, Recorder]
      )

      Enum.each(test_files, &Code.require_file/1)
      ExUnit.run()
    end

    config =
      config
      |> Map.put(:drift, ModelSource.drift(config.scripted))
      |> Map.put(:egress, ModelSource.egress(config.scripted))
      |> Map.put(:harklight, Tightbeam.E2E.Harklight.describe())

    result = Results.write!(config, Recorder.results(), started_at)
    IO.puts("\n" <> File.read!(Path.join(out_dir, "summary.md")))
    IO.puts("e2e: result #{result.status}; written to #{out_dir}")

    case result.status do
      "passed" -> 0
      "failed" -> 1
      "incomplete" -> 3
      "nothing_run" -> 3
    end
  end

  # The release a user upgrades from, for the core, identity and updates
  # upgrade tests:
  # fetched, verified and given its own scripted template once per run.
  # `{:ok, %{package, scripted}}`, or `{:error, reason}`, which fails those
  # tests; nil when the run has none of those areas' scripted tests.
  defp previous_release(package, selection, {:ok, _}, harnesses, run_root, out_dir, repo_root) do
    if Enum.any?(~w(core identity updates), &(&1 in selection.areas)) do
      root = Path.join(run_root, "previous")

      try do
        tag = Package.previous_release!(package)
        previous = Package.resolve!("tag:" <> tag, root, repo_root, out_dir)

        IO.puts(
          "e2e: previous release #{tag} #{Path.basename(previous.tarball)} sha256 #{previous.sha256}"
        )

        case ModelSource.prepare(%{
               package_dir: previous.dir,
               run_root: root,
               machine: E2E.machine(),
               harnesses:
                 for(h <- harnesses, h.available == :ok, Harnesses.scripted?(h.name), do: h.name),
               npm_cache: Path.join(run_root, "npm-cache")
             }) do
          {:ok, scripted} -> {:ok, %{package: previous, scripted: scripted}}
          other -> {:error, "the scripted template for #{tag} failed: #{inspect(other)}"}
        end
      rescue
        error -> {:error, Exception.message(error)}
      end
    end
  end

  defp previous_release(_package, _selection, _scripted, _harnesses, _run_root, _out_dir, _repo),
    do: nil

  defp leg_ready("scripted", _h, {:ok, _}, _run_root, _selection), do: :ok
  defp leg_ready("scripted", _h, {:not_run, reason}, _run_root, _selection), do: {:not_run, reason}

  defp leg_ready("scripted", _h, {:error, reason}, _run_root, _selection),
    do: {:error, "the scripted model source failed to prepare: #{reason_text(reason)}"}

  # A real leg without a working test credential is the one kind of leg that
  # may be skipped without stopping a full run from passing.
  defp leg_ready("real", h, _scripted, run_root, selection) do
    required_kind = if selection.real == "real:claude:smoke", do: "subscription"

    case Harnesses.real_credential(h, run_root, required_kind) do
      {:ok, _kind} -> :ok
      {:not_run, reason} -> {:not_run, reason, :no_credential}
      {:error, reason} -> {:error, reason}
    end
  end

  defp reason_text(reason) when is_binary(reason), do: reason
  defp reason_text(reason), do: inspect(reason)

  defp scripted_descriptor({:ok, run}), do: run
  defp scripted_descriptor(_), do: nil

  # Areas that have tests: the `area:` of every `use Tightbeam.E2E.Case`.
  defp tested_areas(files) do
    files
    |> Enum.flat_map(fn file ->
      Regex.scan(~r/use Tightbeam\.E2E\.Case, area: "([^"]+)"/, File.read!(file),
        capture: :all_but_first
      )
    end)
    |> List.flatten()
    |> Enum.uniq()
    |> Enum.sort()
  end

  # Areas whose tests take no harness leg: `use Tightbeam.E2E.Case, area: "x", legs: :none`.
  defp leg_free_areas(files) do
    files
    |> Enum.flat_map(fn file ->
      Regex.scan(~r/use Tightbeam\.E2E\.Case, area: "([^"]+)", legs: :none/, File.read!(file),
        capture: :all_but_first
      )
    end)
    |> List.flatten()
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp host do
    {os_family, os_name} = :os.type()
    version = :os.version()

    %{
      os: "#{os_name}",
      arch: Package.platform() |> String.split("-", parts: 2) |> List.last(),
      os_version:
        if(is_tuple(version),
          do: version |> Tuple.to_list() |> Enum.join("."),
          else: to_string(version)
        ),
      family: os_family
    }
    |> Map.delete(:family)
  end

  defp github_run do
    with server when is_binary(server) <- System.get_env("GITHUB_SERVER_URL"),
         repo when is_binary(repo) <- System.get_env("GITHUB_REPOSITORY"),
         id when is_binary(id) <- System.get_env("GITHUB_RUN_ID") do
      "#{server}/#{repo}/actions/runs/#{id}"
    else
      _ -> nil
    end
  end

  defp git(repo_root, args) do
    case System.cmd("git", args, cd: repo_root, stderr_to_stdout: true) do
      {out, 0} -> String.trim(out)
      _ -> nil
    end
  end

  defp usage(message) do
    IO.puts(:stderr, "e2e: " <> message)
    System.halt(2)
  end

  defp refuse(message), do: throw({:refuse, message})
end

Tightbeam.E2E.Runner.main(System.argv(), e2e_root)
