defmodule Tightbeam.E2E.Select do
  @moduledoc """
  Turns `--select`, `--change` and `--area` into the set of areas to run, and
  finds the manual (Pi/Cursor) areas a change touches.

  Selections:

  - `full` — every tested area (core included). Its manual check covers the
    changes since the previous release tag.
  - `major` — the areas the change touches, plus core.
  - `flag:NAME` — the areas listed for that flag in the "E2e areas" column of
    `docs/feature-flags.md`, run with the flag on.
  - `targeted` — only the areas the change touches, plus any `--area`.
  - `real:codex:steer-current-turn` — only the real-provider Steer Current
    Turn journey, on the Codex leg alone, with its test credential.
  - `real:claude:smoke` — the default Haiku readiness check and signed-in turn.
  - `real:claude:first-run` — the live Tour Guide journeys.
  - `real:claude:current-models` — exact premium model acceptance.
  - `real:opencode-anthropic:restart` — API-key command and restart recall.

  The change-to-area map is read from the BASE commit's `e2e/areas.toml`, like
  `scripts/ci_pr_mac_scope.py`, so a change cannot rewrite its own judge.
  """

  @real_areas %{
    "real:codex:steer-current-turn" => "steer-current-turn",
    "real:claude:smoke" => "core",
    "real:claude:first-run" => "first-run",
    "real:claude:current-models" => "core",
    "real:opencode-anthropic:restart" => "opencode"
  }

  @areas_path "e2e/areas.toml"
  @flags_doc "docs/feature-flags.md"
  @registry_path "priv/harness_registry.json"

  @doc "Parses an areas.toml document into `%{name => %{paths: [...], manual: bool}}`."
  def parse_areas!(text) do
    {:ok, doc} = Toml.decode(text)

    for {name, area} <- Map.fetch!(doc, "area"), into: %{} do
      {name,
       %{
         paths: Map.get(area, "paths", []),
         manual: Map.get(area, "manual", false),
         registry_entry: Map.get(area, "registry_entry")
       }}
    end
  end

  @doc """
  Resolves the selection. Returns a map with `:kind`, `:flag`, `:areas`
  (tested areas to run, sorted), `:changed_paths`, `:manual` (touched manual
  areas with their files), `:areas_source` and `:warnings`.
  """
  def resolve!(opts, repo_root, package, tested_areas) do
    select = Keyword.fetch!(opts, :select)
    extra = Keyword.get(opts, :area, [])
    change = Keyword.get(opts, :change)

    {kind, flag} =
      case select do
        "full" ->
          {"full", nil}

        "major" ->
          {"major", nil}

        "targeted" ->
          {"targeted", nil}

        "flag:" <> name when name != "" ->
          {"flag", name}

        real when is_map_key(@real_areas, real) ->
          {"real", nil}

        other ->
          raise ArgumentError,
                "--select must be full, major, flag:NAME, targeted or one of #{Enum.join(Map.keys(@real_areas), ", ")} (got #{inspect(other)})"
      end

    if kind in ["major", "targeted"] and is_nil(change) and extra == [] do
      raise ArgumentError, "--select #{kind} needs --change BASE..HEAD or --area"
    end

    unknown = extra -- tested_areas

    if unknown != [],
      do:
        raise(
          ArgumentError,
          "unknown --area #{Enum.join(unknown, ",")}; tested areas: #{Enum.join(tested_areas, ",")}"
        )

    # The manual-check range: the given change, or for `full` the changes since
    # the previous release tag up to the package's own commit.
    {range, range_warning} =
      cond do
        change -> {change, nil}
        kind == "full" -> release_range(repo_root, package)
        true -> {nil, nil}
      end

    {changed, areas_map, areas_source, diff_warnings, ends} =
      case range do
        nil -> {[], current_areas!(repo_root), "working tree", [], nil}
        range -> changed_paths(repo_root, range)
      end

    touched =
      changed
      |> touched_areas(areas_map)
      |> only_changed_registry_entries(areas_map, repo_root, ends)

    changed_tested = touched |> Map.keys() |> Enum.filter(&(&1 in tested_areas))

    {areas, flag_env} =
      case kind do
        "full" -> {tested_areas, %{}}
        "major" -> {Enum.uniq(["core" | changed_tested ++ extra]), %{}}
        "targeted" -> {Enum.uniq(if(change, do: changed_tested, else: []) ++ extra), %{}}
        "flag" -> flag_areas!(repo_root, flag, extra)
        "real" -> {[Map.fetch!(@real_areas, select)], %{}}
      end

    # A flag may list an area that has no tests yet: what exists runs, and the
    # missing area is reported.
    {areas, flag_untested} = Enum.split_with(areas, &(&1 in tested_areas))

    # Areas the map names that have no tests yet (e.g. the reserved Harklight
    # slot) are reported, never counted as passed.
    untested =
      case kind do
        "full" ->
          areas_map
          |> Enum.reject(fn {n, a} -> a.manual or n in tested_areas end)
          |> Enum.map(&elem(&1, 0))

        _ ->
          touched |> Map.keys() |> Enum.reject(&(&1 in tested_areas or manual?(&1, areas_map)))
      end
      |> Enum.concat(flag_untested)
      |> Enum.uniq()

    manual =
      for {name, files} <- touched, manual?(name, areas_map) do
        %{
          area: name,
          harness: String.replace_prefix(name, "manual:", ""),
          files: files,
          range: range
        }
      end

    %{
      kind: kind,
      flag: flag,
      real: if(kind == "real", do: select),
      real_harness: if(kind == "real", do: select |> String.split(":") |> Enum.at(1)),
      flag_env: flag_env,
      change: change,
      manual_range: range,
      areas: Enum.sort(areas),
      untested_areas: Enum.sort(untested),
      changed_paths: changed,
      manual: Enum.sort_by(manual, & &1.area),
      areas_source: areas_source,
      warnings: Enum.reject([range_warning | diff_warnings], &is_nil/1)
    }
  end

  defp manual?(name, areas_map), do: get_in(areas_map, [name, :manual]) == true

  @doc "Maps changed paths to `%{area => [paths]}` with the given areas map."
  def touched_areas(paths, areas_map) do
    for {name, area} <- areas_map,
        files = Enum.filter(paths, fn path -> Enum.any?(area.paths, &glob_match?(&1, path)) end),
        files != [],
        into: %{},
        do: {name, files}
  end

  @doc "Whether `path` matches the glob (`*` within a segment, `**` across)."
  def glob_match?(glob, path) do
    regex =
      glob
      |> String.split("**")
      |> Enum.map(fn part ->
        part |> String.split("*") |> Enum.map(&Regex.escape/1) |> Enum.join("[^/]*")
      end)
      |> Enum.join(".*")

    Regex.match?(~r/\A#{regex}\z/, path)
  end

  defp current_areas!(repo_root),
    do: repo_root |> Path.join(@areas_path) |> File.read!() |> parse_areas!()

  # The harness registry holds every harness's entry in one file. An area with
  # `registry_entry` counts that file only when its own entry changed, so
  # another harness's edit does not select it (Pi/Cursor banner: only a change
  # to their own adapter code, pins or patches raises it).
  defp only_changed_registry_entries(touched, _areas_map, _repo_root, nil), do: touched

  defp only_changed_registry_entries(touched, areas_map, repo_root, {from, to}) do
    touched
    |> Enum.map(fn {name, files} ->
      entry = get_in(areas_map, [name, :registry_entry])

      files =
        Enum.reject(files, fn file ->
          file == @registry_path and entry != nil and
            registry_entry(repo_root, from, entry) == registry_entry(repo_root, to, entry)
        end)

      {name, files}
    end)
    |> Enum.reject(fn {_name, files} -> files == [] end)
    |> Map.new()
  end

  defp registry_entry(repo_root, commit, id) do
    case System.cmd("git", ["show", "#{commit}:#{@registry_path}"],
           cd: repo_root,
           stderr_to_stdout: true
         ) do
      {text, 0} ->
        case JSON.decode(text) do
          {:ok, entries} when is_list(entries) -> Enum.find(entries, &(&1["id"] == id))
          _ -> {:unreadable, text}
        end

      _ ->
        nil
    end
  end

  defp changed_paths(repo_root, range) do
    [base, head] =
      case String.split(range, "..", parts: 2) do
        [b, h] when b != "" and h not in ["", "."] -> [b, String.trim_leading(h, ".")]
        _ -> raise ArgumentError, "--change must be BASE..HEAD (got #{inspect(range)})"
      end

    ensure_commit(repo_root, base)
    ensure_commit(repo_root, head)
    merge_base = git!(repo_root, ["merge-base", base, head]) |> String.trim()

    paths =
      git!(repo_root, [
        "diff",
        "--no-ext-diff",
        "--no-renames",
        "--name-only",
        merge_base,
        head,
        "--"
      ])
      |> String.split("\n", trim: true)

    case System.cmd("git", ["show", "#{merge_base}:#{@areas_path}"],
           cd: repo_root,
           stderr_to_stdout: true
         ) do
      {text, 0} ->
        {paths, parse_areas!(text), "base #{merge_base}", [], {merge_base, head}}

      _ ->
        {paths, current_areas!(repo_root), "working tree",
         [
           "the base commit #{merge_base} has no #{@areas_path}; areas were mapped with this checkout's copy"
         ], {merge_base, head}}
    end
  end

  # For `full`: from the previous published release (not a pre-release, such
  # as a failed candidate's tag) to the package's commit, so the banner covers
  # everything this release would ship. The previous published release is the
  # newest one the package's commit does not come before; it need not be an
  # ancestor (releases have been cut from version branches), since
  # `tag..commit` is what the package has that the release did not.
  defp release_range(repo_root, package) do
    commit = package.commit

    with {:commit, c} when is_binary(c) <- {:commit, commit},
         :ok <- ensure_commit(repo_root, commit),
         {:ok, published} <- published_releases(),
         {:ok, tag} <- previous_published(repo_root, commit, published) do
      {"#{tag}..#{commit}", nil}
    else
      {:commit, nil} ->
        {nil, "the package names no source commit, so the Pi/Cursor change check could not run"}

      {:error, why} ->
        {nil, "#{why}; the Pi/Cursor change check could not run"}
    end
  end

  defp published_releases do
    case System.cmd(
           "gh",
           [
             "release",
             "list",
             "-R",
             Tightbeam.E2E.Package.repository(),
             "--exclude-pre-releases",
             "--exclude-drafts",
             "--limit",
             "1000",
             "--json",
             "tagName",
             "--jq",
             ".[].tagName"
           ],
           stderr_to_stdout: true
         ) do
      # Newest first.
      {out, 0} -> {:ok, String.split(out, "\n", trim: true)}
      {out, _} -> {:error, "could not list published releases (#{String.trim(out)})"}
    end
  rescue
    error -> {:error, "could not list published releases (#{Exception.message(error)})"}
  end

  defp previous_published(repo_root, commit, published) do
    Enum.find(published, fn tag ->
      {_, code} =
        System.cmd("git", ["merge-base", "--is-ancestor", commit, tag],
          cd: repo_root,
          stderr_to_stdout: true
        )

      # 1: the commit is not in that release. 0 (it is) or an error (the tag
      # is not here) rules the tag out.
      code == 1
    end)
    |> case do
      nil -> {:error, "no published release before #{commit}"}
      tag -> {:ok, tag}
    end
  end

  defp ensure_commit(repo_root, ref) do
    case System.cmd("git", ["rev-parse", "--verify", "--quiet", ref <> "^{commit}"],
           cd: repo_root,
           stderr_to_stdout: true
         ) do
      {_, 0} ->
        :ok

      _ ->
        _ =
          System.cmd("git", ["fetch", "--quiet", "--tags", "origin", ref],
            cd: repo_root,
            stderr_to_stdout: true
          )

        :ok
    end
  end

  # The flag register's "E2e areas" column, read from this checkout.
  defp flag_areas!(repo_root, flag, extra) do
    doc = File.read!(Path.join(repo_root, @flags_doc))

    row =
      doc
      |> String.split("\n")
      |> Enum.find(fn line -> line =~ ~r/^\| `?#{Regex.escape(flag)}`? \|/ end) ||
        raise ArgumentError, "flag #{flag} is not in #{@flags_doc}"

    cells =
      row |> String.trim() |> String.trim("|") |> String.split(" | ") |> Enum.map(&String.trim/1)

    header = flag_header!(doc, row)

    index =
      Enum.find_index(header, &(&1 == "E2e areas")) ||
        raise "#{@flags_doc} has no E2e areas column for #{flag}"

    areas =
      cells
      |> Enum.at(index, "")
      |> String.split(~r/[,\s`]+/, trim: true)
      |> Enum.reject(&(&1 in ["—", "-", "None"]))

    if areas == [] and extra == [],
      do: raise(ArgumentError, "flag #{flag} lists no E2e areas in #{@flags_doc}")

    env = flag_env!(flag)
    {Enum.uniq(areas ++ extra), env}
  end

  defp flag_header!(doc, row) do
    doc
    |> String.split("\n")
    |> Enum.take_while(&(&1 != row))
    |> Enum.filter(
      &(String.starts_with?(&1, "| Flag |") or String.starts_with?(&1, "| Switch |"))
    )
    |> List.last()
    |> Kernel.||(raise "no table header above the #{row} row")
    |> String.trim()
    |> String.trim("|")
    |> String.split(" | ")
    |> Enum.map(&String.trim/1)
  end

  # The flag's startup environment variable, from the code register, set to
  # the "on" value its own parser accepts. Settings that are not on/off
  # switches (a mode, a cap, a raw value) have no single "on" value.
  defp flag_env!(flag) do
    entry =
      Enum.find(Tightbeam.FeatureFlags.register(), &(&1.name == flag)) ||
        raise ArgumentError, "flag #{flag} is not in Tightbeam.FeatureFlags.register/0"

    env =
      entry.environment_key ||
        raise ArgumentError, "flag #{flag} has no startup environment variable to turn it on"

    case entry.parser do
      parser when parser in [:boolean, :enable_only] ->
        %{env => "true"}

      parser when parser in [:numeric_boolean, :one_only] ->
        %{env => "1"}

      parser ->
        raise ArgumentError,
              "flag #{flag} is a #{inspect(parser)} setting, not an on/off switch; flag: selection covers on/off switches only"
    end
  end

  defp git!(repo_root, args) do
    case System.cmd("git", args, cd: repo_root, stderr_to_stdout: true) do
      {out, 0} -> out
      {out, code} -> raise "git #{Enum.join(args, " ")} failed (#{code}): #{String.trim(out)}"
    end
  end
end
