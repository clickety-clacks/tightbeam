defmodule Tightbeam.E2E.Results do
  @moduledoc """
  Writes `OUT/e2e-result.json` and `OUT/summary.md`.

  Overall status:

  - `passed` — at least one test ran and none failed;
  - `failed` — any test failed;
  - `incomplete` — a `full` run in which a leg did not run for a reason
    other than a missing real credential (for example, the scripted model
    server could not start on this host), or in which a test or check of an
    area recorded `not_run` (for example, the harklight area could not run
    on Linux). Nothing failed, but the suite did not run, so this is not a
    pass;
  - `nothing_run` — no test ran. This is not a pass.

  A leg that cannot run is `not_run` with its reason. A real leg without a
  working test credential never stops a run from passing; in `full`, any other
  leg that did not run makes the run `incomplete`. Outside `full`, a leg that
  did not run is reported but does not change the status. A row an area
  records as `not_applicable` (the harklight area on a platform where the
  Harklight releases do not run) is shown, and never affects the status. The
  Pi/Cursor banner never affects the status.
  """

  @format "tightbeam-e2e-result/v1"

  def write!(config, tests, started_at) do
    harness_rows = Enum.map(config.harnesses, &harness_json/1)
    not_run = not_run_tests(config)
    all_tests = tests ++ not_run
    ran = Enum.filter(tests, &(&1.status in ["pass", "fail"]))

    status =
      cond do
        Enum.any?(all_tests, &(&1.status == "fail")) ->
          "failed"

        ran == [] ->
          "nothing_run"

        blocking_legs(config) != [] ->
          "incomplete"

        config.selection.kind in ["full", "real"] and
            Enum.any?(tests, &(&1.status == "not_run")) ->
          "incomplete"

        true ->
          "passed"
      end

    package = config.package
    selection = config.selection

    manual =
      for m <- selection.manual do
        %{
          harness: m.harness,
          area: m.area,
          files: m.files,
          range: m.range,
          package_sha256: package.sha256,
          message: "Needs a real signed-in #{display(m.harness)} test"
        }
      end

    result = %{
      format: @format,
      status: status,
      started_at: started_at,
      finished_at: DateTime.utc_now() |> DateTime.to_iso8601(),
      package: %{
        source: package.source,
        kind: package.kind,
        file: Path.basename(package.tarball),
        sha256: package.sha256,
        sha256_verified_against_sums: package.sums_verified,
        release_evidence: package.release_evidence,
        release_evidence_note:
          case package.kind do
            "build" -> "assembled from a commit by this run; never valid release evidence"
            "file" -> "a local file; only candidate: and tag: packages are release evidence"
            _ -> nil
          end,
        platform: package.platform,
        version: package.version,
        commit: package.commit,
        tag: package.tag,
        candidate_linux_sha256: package.candidate_linux_sha256
      },
      selection: %{
        kind: selection.kind,
        flag: selection.flag,
        flag_env: selection.flag_env,
        change: selection.change,
        areas: selection.areas,
        areas_without_tests: selection.untested_areas,
        areas_map_source: selection.areas_source,
        manual_check_range: selection.manual_range
      },
      host: %{os: config.host.os, arch: config.host.arch, os_version: config.host.os_version},
      harness_cli: harness_rows,
      legs: Enum.map(config.legs, &leg_json/1),
      harklight: Map.get(config, :harklight),
      checkout_commit: config.checkout_commit,
      github_run: config.github_run,
      manual_checks: manual,
      drift: Map.get(config, :drift),
      egress: Map.get(config, :egress),
      warnings: config.warnings ++ selection.warnings,
      counts: %{
        pass: Enum.count(all_tests, &(&1.status == "pass")),
        fail: Enum.count(all_tests, &(&1.status == "fail")),
        not_run: Enum.count(all_tests, &(&1.status == "not_run")),
        not_applicable: Enum.count(all_tests, &(&1.status == "not_applicable"))
      },
      tests: all_tests
    }

    File.mkdir_p!(config.out_dir)
    File.write!(Path.join(config.out_dir, "e2e-result.json"), JSON.encode!(result) <> "\n")
    File.write!(Path.join(config.out_dir, "summary.md"), summary(result))
    result
  end

  # In `full`, every leg must run for the run to pass, except a real leg whose
  # harness has no working test credential (operator ruling).
  defp blocking_legs(%{selection: %{kind: "full"}, legs: legs}),
    do: Enum.filter(legs, &(&1.status == :not_run and not &1.no_credential))

  defp blocking_legs(_config), do: []

  # A leg that did not run records a not_run row per area it would have
  # covered, so the summary shows exactly what was not tested.
  defp not_run_tests(config) do
    leg_free = Map.get(config, :leg_free_areas, [])

    for leg <- config.legs,
        leg.status in [:not_run, :error],
        area <-
          if(config.selection.kind == "real",
            do: config.selection.areas,
            else: leg_areas(leg, config.selection.areas)
          ),
        leg.source == "real" or area not in leg_free do
      %{
        id: "#{area}-#{leg.harness}-#{leg.source}",
        name: if(leg.source == "real", do: "real signed-in turn", else: area),
        area: area,
        harness: leg.harness,
        model_source: leg.source,
        # A leg whose model source failed to prepare is a failure, in every
        # selection; any other leg that could not run is not_run.
        status: if(leg.status == :error, do: "fail", else: "not_run"),
        duration_ms: 0,
        reason: leg.reason,
        evidence: nil
      }
    end
  end

  defp leg_areas(%{harness: "opencode-" <> _}, areas),
    do: Enum.filter(areas, &(&1 == "opencode"))

  defp leg_areas(%{source: "real"}, areas), do: Enum.filter(areas, &(&1 == "core"))
  defp leg_areas(_leg, areas), do: areas

  defp leg_json(leg) do
    %{
      harness: leg.harness,
      model_source: leg.source,
      status: Atom.to_string(leg.status),
      reason: leg.reason,
      missing_real_credential: leg.no_credential
    }
  end

  defp harness_json(h) do
    %{
      name: h.name,
      cli_version: h.cli_version,
      model: h.model,
      effort: h.effort,
      credential_kind: h.kind
    }
  end

  defp display("pi"), do: "Pi"
  defp display("cursor"), do: "Cursor"
  defp display(other), do: other

  @doc "The Markdown summary."
  def summary(r) do
    banner =
      for m <- r.manual_checks do
        """
        > [!WARNING]
        > **Needs a real signed-in #{display(m.harness)} test.** This package changes #{display(m.harness)} files that the e2e suite does not test (#{m.range || "change range"}). Package sha256 `#{r.package.sha256}`.
        > #{Enum.map_join(m.files, "\n> ", &"- `#{&1}`")}
        """
      end

    incomplete =
      if r.status == "incomplete",
        do: [
          "> [!CAUTION]\n> **Full run incomplete: not a pass.** Nothing failed, but the legs marked below, or tests marked NOT_RUN in the table, did not run, so the full suite was not run on this package.\n"
        ],
        else: []

    not_run =
      for leg <- r.legs, leg.status in ["not_run", "error"] do
        effect =
          cond do
            leg.missing_real_credential -> " (no working real credential; does not stop a pass)"
            r.selection.kind == "full" -> " (stops this full run from passing)"
            true -> ""
          end

        label = if leg.status == "error", do: "FAILED (could not start)", else: "NOT RUN"

        effect = if leg.status == "error", do: "", else: effect

        "> [!CAUTION]\n> **#{leg.harness} (#{leg.model_source}): #{label}**#{effect} — #{leg.reason}\n"
      end

    build_note =
      case r.package.kind do
        "build" ->
          [
            "> [!NOTE]\n> Package built from a commit by this run (`#{r.package.source}`). Never valid release evidence.\n"
          ]

        "file" ->
          [
            "> [!NOTE]\n> Package from a local file (`#{r.package.source}`). Not release evidence: only `candidate:` and `tag:` packages are.\n"
          ]

        _ ->
          []
      end

    rows =
      Enum.map_join(r.tests, "\n", fn t ->
        reason =
          (t[:reason_short] || t.reason || "")
          |> String.split("\n")
          |> hd()
          |> String.slice(0, 200)

        evidence = if t.evidence, do: "`#{t.evidence}`", else: ""

        "| #{t.area} | #{t.name} | #{t.harness} | #{t.model_source} | #{String.upcase(t.status)} | #{div(t.duration_ms, 1000)}s | #{escape(reason)} #{evidence} |"
      end)

    warnings = Enum.map_join(r.warnings, "\n", &"- #{&1}")

    Enum.join(banner ++ incomplete ++ not_run ++ build_note, "\n") <>
      """

      # Tightbeam e2e: #{String.upcase(r.status)}

      - Package: `#{r.package.source}` — `#{r.package.file}` sha256 `#{r.package.sha256}` (verified against SHA256SUMS: #{r.package.sha256_verified_against_sums})
      - Commit: `#{r.package.commit}` #{r.package.tag || ""}
      - Selection: #{r.selection.kind}#{if r.selection.flag, do: " (#{r.selection.flag} on)", else: ""} — areas: #{Enum.join(r.selection.areas, ", ")}
      - Areas selected without tests yet: #{case r.selection.areas_without_tests do
        [] -> "none"
        list -> Enum.join(list, ", ")
      end}
      - Host: #{r.host.os} #{r.host.arch}
      - Harness CLIs: #{Enum.map_join(r.harness_cli, "; ", &"#{&1.name} #{&1.cli_version || "absent"} (#{&1.model})")}
      #{harklight_line(r.harklight)}- Legs: #{Enum.map_join(r.legs, "; ", &"#{&1.harness} #{&1.model_source}: #{&1.status}")}
      - Counts: #{r.counts.pass} pass, #{r.counts.fail} fail, #{r.counts.not_run} not run#{if r.counts.not_applicable > 0, do: ", #{r.counts.not_applicable} not applicable on this platform", else: ""}

      | Area | Test | Harness | Model source | Result | Time | Detail |
      | --- | --- | --- | --- | --- | --- | --- |
      #{rows}
      #{if r.drift, do: "\nDrift between real and scripted replies (never fails the run):\n\n```json\n" <> JSON.encode!(r.drift) <> "\n```\n", else: ""}
      #{egress_section(r.egress)}
      #{if warnings != "", do: "\nWarnings:\n" <> warnings, else: ""}
      """
  end

  defp egress_section(nil), do: ""

  defp egress_section(%{"tests" => tests}) do
    rows =
      for {test, attempts} <- Enum.sort(tests), a <- attempts do
        "| #{escape(test)} | #{escape(a["host"])} | #{a["via"]} | #{escape(a["process"] || "unknown")} | #{a["count"]} |"
      end

    """

    Outside connection attempts (blocked, never fail):

    | Test | Host | Via | Process | Count |
    | --- | --- | --- | --- | --- |
    #{Enum.join(rows, "\n")}
    """
  end

  defp harklight_line(nil), do: ""

  defp harklight_line(%{status: status, reason: reason}),
    do: "- Harklight: #{String.replace(status, "_", " ")} — #{reason}\n"

  defp harklight_line(h) do
    server = h[:server] || %{}
    agent = h[:agent] || %{}
    window = h[:chat_window] || %{}

    "- Harklight: Server #{server[:tag] || "?"} (sha256 `#{server[:sha256] || "?"}`, bring-up: #{server[:bring_up] || "?"}); " <>
      "Agent under test: bundled #{agent[:version] || "?"} (sha256 `#{agent[:sha256] || "?"}`); " <>
      "Chat window: #{window[:mode] || "?"}#{if window[:note], do: " — " <> window[:note], else: ""}\n"
  end

  defp escape(text), do: String.replace(text, "|", "\\|")
end
