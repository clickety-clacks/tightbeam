defmodule Tightbeam.Identity do
  @moduledoc """
  The served-identity seam.

  `identity/` is a git repository: `tightbeam/upstream` records the last
  published product snapshot, `tightbeam/product-baseline` records its
  attributable base, `main` carries local customization, and `tightbeam/live`
  is the only publication sessions read. Provisioning
  resolves `tightbeam/live` once, reads guidance and skills through that OID,
  materializes only the reserved `tightbeam__*` skill namespace at the
  session cwd, and returns the OID to stamp on the session row.
  """

  require Logger

  alias Tightbeam.{Archetypes, Credentials, ErrorDiagnostic, Harness}
  alias Tightbeam.Harness.Support
  alias Tightbeam.Identity.{GithubSource, Provenance, Renderer}
  alias Tightbeam.RowReactions.Plan

  @upstream "tightbeam/upstream"
  @live "tightbeam/live"
  @product_baseline "tightbeam/product-baseline"
  @product_incoming "tightbeam/product-incoming"
  @product_metadata_trailer "Tightbeam-Identity-Product-Metadata"
  @required_refs ["main", @upstream, @live]
  @reserved_prefix "tightbeam__"
  @not_live "nothing changed live, and sessions keep being served the live revision."
  @publish_step "A successful `tightbeam identity edit` publishes everything on main."
  @publish_step_later "Once it does, a successful `tightbeam identity edit` publishes everything on main."
  @seed_owned_paths ["archetypes/default.toml", "guidance/operating-model.md"]
  @tour_guide_seed_path "archetypes/tour-guide.toml"
  @handoff_seed_path "rules/row-reaction-handoff.toml"
  @product_path_overrides ["guidance/operating-manual.md"]
  @bundle_doc_paths ~w(capabilities.md intake.md preferred-models.md manifest.toml)
  @bundle_setup_path "setup.md"
  @shared_bundle_dirs ~w(guidance skills reminders)
  @sentinel_keys ~w(name command requires events)
  @sentinel_event_keys ~w(name description details witness)
  @sentinel_event_detail_keys ~w(name description)
  @env_name ~r/^[A-Z_][A-Z0-9_]*$/
  @render_contract "universal-root-render-v1"
  @universal_roots ["operating-model.md", "operating-manual.md"]

  @type harness :: atom()
  @type snapshot :: %{
          revision: String.t(),
          render_contract: String.t(),
          guidance_digest: String.t(),
          archetype: Archetypes.t(),
          guidance: String.t(),
          skills: %{optional(String.t()) => binary()}
        }

  @doc "The immutable served-guidance composition contract."
  def render_contract, do: @render_contract

  @doc "Names of shipped bundles and bundles in the published identity."
  def public_kungfu_names(base_dir) do
    dir = identity_dir(base_dir)

    installed =
      if File.dir?(Path.join(dir, ".git")) do
        git_output!(dir, ["ls-tree", "-r", "-z", "--name-only", @live, "--", "kungfu"])
        |> String.split(<<0>>, trim: true)
        |> Enum.flat_map(fn path ->
          case String.split(path, "/") do
            ["kungfu", name, "manifest.toml"] -> [name]
            _ -> []
          end
        end)
      else
        []
      end

    Enum.sort(Enum.uniq(available_bundle_names() ++ installed))
  end

  @doc "Serve the three public document paths unchanged, with hashes of the served bytes."
  def public_kungfu(base_dir, name) do
    unless is_binary(name) and Regex.match?(~r/^[A-Za-z0-9][A-Za-z0-9_-]*$/, name),
      do: raise(ArgumentError, "invalid kungfu name")

    dir = identity_dir(base_dir)
    available = Enum.find(available_bundles(), &(&1.name == name))
    manifest_path = Path.join(["kungfu", name, "manifest.toml"])
    installed? = File.dir?(Path.join(dir, ".git")) and path_exists_at?(dir, @live, manifest_path)

    banked_secret_values =
      if installed? or not is_nil(available), do: banked_secret_values(base_dir), else: []

    cond do
      installed? ->
        revision = git_output!(dir, ["rev-parse", @live])
        manifest = bundle_manifest!(git_show!(dir, revision, manifest_path), manifest_path)

        documents =
          for path <- ~w(README.md capabilities.md preferred-models.md),
              relative = Path.join(["kungfu", name, path]),
              path_exists_at?(dir, revision, relative),
              do:
                public_document(
                  path,
                  git_show_bytes!(dir, revision, relative),
                  banked_secret_values
                )

        %{
          "name" => name,
          "purpose" => manifest.purpose,
          "phrases" => Enum.sort(manifest.phrases),
          "rootArchetype" => manifest.root_archetype,
          "installedRevision" => revision,
          "status" => "installed",
          "documents" => documents,
          "rowVersion" => 1
        }

      available ->
        documents =
          for path <- ~w(README.md capabilities.md preferred-models.md),
              full = Path.join(bundle_dir(name), path),
              File.regular?(full),
              do: public_document(path, File.read!(full), banked_secret_values)

        %{
          "name" => name,
          "purpose" => available.purpose,
          "phrases" => Enum.sort(available.phrases),
          "rootArchetype" => available.root_archetype,
          "installedRevision" => nil,
          "status" => "available",
          "documents" => documents,
          "rowVersion" => 1
        }

      true ->
        nil
    end
  end

  defp public_document(path, bytes, banked_secret_values) do
    bytes = replace_banked_secret_values(bytes, banked_secret_values)

    %{
      "path" => path,
      "content" => bytes,
      "sha256" => :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
    }
  end

  defp banked_secret_values(base_dir) do
    base_dir
    |> Credentials.credential_secret_paths()
    |> Enum.sort()
    |> Enum.flat_map(fn path ->
      if regular_banked_file?(base_dir, path) do
        bytes = File.read!(path)

        if bytes != "" and String.valid?(bytes) do
          [bytes, String.trim(bytes)]
        else
          []
        end
      else
        []
      end
    end)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
    |> Enum.sort_by(&byte_size/1, :desc)
  end

  defp regular_banked_file?(base_dir, path) do
    base_dir = Path.expand(base_dir)
    path = Path.expand(path)
    relative = Path.relative_to(path, base_dir)
    parts = Path.split(relative)
    final_index = length(parts) - 1

    if relative == path or relative in ["", "."] or ".." in parts do
      false
    else
      parts
      |> Enum.with_index()
      |> Enum.reduce_while(base_dir, fn {part, index}, current ->
        candidate = Path.join(current, part)

        case File.lstat(candidate) do
          {:ok, %File.Stat{type: :directory}} when index < final_index ->
            {:cont, candidate}

          {:ok, %File.Stat{type: :regular}} when index == final_index ->
            {:halt, :regular}

          {:ok, %File.Stat{}} ->
            {:halt, :ignore}

          {:error, reason} ->
            raise File.Error, action: "inspect credential bank", path: candidate, reason: reason
        end
      end) == :regular
    end
  end

  defp replace_banked_secret_values(content, banked_secret_values) do
    Enum.reduce(banked_secret_values, content, fn value, sanitized ->
      String.replace(sanitized, value, "[redacted-secret]")
    end)
  end

  @doc false
  def init_after_admission!(base_dir, db, seed \\ :neutral)
      when seed in [:neutral, :tour_guide] do
    :ok = Tightbeam.DB.assert_base_admitted!(db, base_dir)
    init_with_seed!(base_dir, seed)
  end

  @doc "Seed a new organization with the neutral identity substrate."
  @spec init!(String.t()) :: :initialized | :noop
  def init!(base_dir), do: init_with_seed!(base_dir, :neutral)

  @doc false
  def remove_obsolete_briefing_placeholder!(base_dir) do
    dir = identity_dir(base_dir)
    live = current_live_revision!(base_dir)

    obsolete_paths =
      Enum.filter(
        [
          "rules/harklight-decision-request-briefing.toml",
          "rules/briefings.toml",
          "kungfu/harklight-decision-briefings/rules/briefings.toml"
        ],
        fn path ->
          tree_entry(dir, live, path) &&
            obsolete_briefing_placeholder?(git_show_bytes!(dir, live, path))
        end
      )

    if obsolete_paths != [] and
         git_output!(dir, ["rev-parse", "main"]) == live and
         git_output!(dir, ["branch", "--show-current"]) == "main" and
         git_output!(dir, ["status", "--porcelain"]) == "" do
      receipt_paths =
        for name <- learned_bundle_names(dir),
            receipt = read_receipt!(dir, "main", name),
            Enum.any?(obsolete_paths, &(&1 in receipt.paths)),
            do: receipt_path(name)

      paths = obsolete_paths ++ receipt_paths

      fingerprint =
        try do
          Enum.each(obsolete_paths, fn path ->
            File.rm!(Path.join(dir, path))
            remove_path_from_receipts!(dir, path)
          end)

          fingerprint = validate_candidate_tree!(dir, live)
          git!(dir, ["add", "--" | paths])

          git!(
            dir,
            ["commit", "-m", "identity: remove obsolete briefing placeholder", "--" | paths],
            "tightbeam"
          )

          fingerprint
        rescue
          error ->
            git!(dir, ["restore", "--staged", "--worktree", "--" | paths])
            reraise error, __STACKTRACE__
        end

      candidate = candidate_result(dir, live, fingerprint)
      {:ok, _revision} = publish_live!(base_dir, candidate)
    end

    :ok
  end

  defp obsolete_briefing_placeholder?(bytes) do
    with {:ok, %{"rule" => [%{"notice" => %{"prompt" => prompt}} = rule]} = document}
         when map_size(document) == 1 and is_binary(prompt) <- Toml.decode(bytes) do
      prompt_hash = Base.encode16(:crypto.hash(:sha256, prompt), case: :lower)
      # Compare the entire decoded rule. Keep only the historical prompt digest
      # in production so the retired text does not ship with the cleanup.
      rule = put_in(rule, ["notice", "prompt"], prompt_hash)

      notice = %{
        "name" => "harklight-decision-request-briefing",
        "verb" => "condition",
        "edges" => ["row-commit"],
        "effect" => "notice",
        "text" => "send a filed decision request to its configured briefing consumer",
        "deny_when" => [
          %{"fact" => "condition_fact.kind", "op" => "eq", "value" => "decision-request-filed"},
          %{
            "fact" => "decision_request.addressed_principal",
            "op" => "eq",
            "value" => "user:CONFIGURE_OWNER_ID"
          },
          %{"fact" => "condition_fact.matches", "op" => "eq", "value" => true}
        ],
        "notice" => %{
          "target_role" => "CONFIGURE_DECISION_BRIEFING_ROLE",
          "prompt" => "1c98e1da0fbe16f1d8dbaeb90e3887bf2e238d4e90095910a8d30a3b818e3dd1"
        }
      }

      seed =
        notice
        |> Map.put("archetypes", ["*"])
        |> put_in(
          ["notice", "prompt"],
          "6e3f065fc47f33a050722181625c0b7f2fa3a25bbe62e16c5862ee86313ef63e"
        )

      rule === notice or rule === Map.put(notice, "archetypes", ["*"]) or rule === seed
    else
      _ -> false
    end
  end

  defp init_with_seed!(base_dir, seed) do
    identity_dir = identity_dir(base_dir)

    lock = {{__MODULE__, :init, Path.expand(identity_dir)}, self()}

    :global.trans(lock, fn ->
      init_identity!(identity_dir, seed)
    end)
  end

  defp init_identity!(identity_dir, seed) do
    if File.dir?(Path.join(identity_dir, ".git")) do
      verify_required_refs!(identity_dir)

      if required_ref_exists?(identity_dir, "main"),
        do: maybe_mint_grandfather_receipt!(identity_dir)

      :noop
    else
      if seed == :tour_guide and File.lstat(identity_dir) != {:error, :enoent} do
        raise ArgumentError, "Tour Guide seed requires an absent identity directory"
      end

      candidate =
        identity_dir <> ".candidate-" <> Integer.to_string(System.unique_integer([:positive]))

      try do
        File.mkdir_p!(candidate)
        git!(candidate, ["init", "-b", "main"])
        replace_with_entries!(candidate, seed_entries(seed))
        validate_tree!(candidate)
        git!(candidate, ["add", "-A"])
        git!(candidate, ["commit", "-m", "seed: neutral-identity"], "tightbeam")
        revision = git_output!(candidate, ["rev-parse", "main"])
        validate_revision_dir!(candidate, revision)
        git!(candidate, ["branch", @upstream])
        git!(candidate, ["branch", @live])
        git!(candidate, ["branch", @product_baseline])
        File.rm_rf!(identity_dir)
        File.rename!(candidate, identity_dir)
        :initialized
      after
        observe_identity_cleanup(File.rm_rf(candidate), "remove initialization candidate")
      end
    end
  end

  defp verify_required_refs!(identity_dir) do
    missing = Enum.reject(@required_refs, &required_ref_exists?(identity_dir, &1))

    Enum.each(missing -- [@live], fn ref ->
      Logger.warning("identity synchronization unavailable: missing ref #{ref}")
    end)

    missing = Enum.filter(missing, &(&1 == @live))

    if missing != [] do
      repair =
        if any_ref_exists?(identity_dir) do
          # Refs exist, so this is a repository that PREDATES something rather than a
          # broken one, and missing refs are only its first symptom: its tree can also
          # be too old to serve (see `required_fragment!`). Creating the refs alone
          # fixes the half that raised here and leaves the other half to fail at the
          # next session provisioning, so the repair names both steps.
          Enum.map_join(missing, "; ", fn
            "main" -> "restore main from a known-good identity backup"
            ref -> "git -C #{identity_dir} branch #{ref} main"
          end) <> "; then tightbeam identity relearn"
        else
          "remove #{identity_dir} and re-boot to re-learn"
        end

      raise ArgumentError,
            "identity repository is missing required refs: #{Enum.join(missing, ", ")}. Repair with: #{repair}"
    end
  end

  defp required_ref_exists?(identity_dir, ref) do
    full_ref = "refs/heads/#{ref}"

    case System.cmd("git", ["rev-parse", "--verify", "--quiet", full_ref],
           cd: identity_dir,
           stderr_to_stdout: true
         ) do
      {_output, 0} -> true
      {_output, 1} -> false
      {output, status} -> raise "git rev-parse failed (#{status}): #{String.trim(output)}"
    end
  end

  defp any_ref_exists?(identity_dir) do
    identity_dir
    |> git_output!(["for-each-ref", "--format=%(refname)"])
    |> String.trim()
    |> Kernel.!=("")
  end

  @doc "Resolve the sole publication pointer."
  @spec live_revision!(String.t()) :: String.t()
  def live_revision!(base_dir) do
    init!(base_dir)
    git_output!(identity_dir(base_dir), ["rev-parse", @live])
  end

  @doc false
  def with_live_revision_lock(base_dir, fun) when is_function(fun, 1) do
    init!(base_dir)
    with_live_revision_lock_in_dir(identity_dir(base_dir), fun)
  end

  @doc false
  # For a caller that resolved the live revision earlier in the same pass and
  # takes the lock once per session: the same lock without repeating the
  # repository checks of `init!/1`, and with a bounded wait. Returns `:aborted`
  # when the lock stayed held for all `retries` further attempts.
  def with_live_revision_lock(base_dir, retries, fun)
      when is_integer(retries) and retries >= 0 and is_function(fun, 1) do
    identity_dir = identity_dir(base_dir)
    lock = {{__MODULE__, :live_revision, Path.expand(identity_dir)}, self()}

    :global.trans(
      lock,
      fn -> fun.(git_output!(identity_dir, ["rev-parse", @live])) end,
      [node() | Node.list()],
      retries
    )
  end

  @doc false
  # The publication pointer alone, for a caller that already ran
  # `live_revision!/1` in the same pass.
  def current_live_revision!(base_dir),
    do: git_output!(identity_dir(base_dir), ["rev-parse", @live])

  # A session's stamp is committed under this lock. Live-ref writers take the
  # same lock so an older projection cannot write after a newer revision
  # becomes live.
  defp with_live_revision_lock_in_dir(identity_dir, fun) do
    lock = {{__MODULE__, :live_revision, Path.expand(identity_dir)}, self()}

    :global.trans(lock, fn ->
      fun.(git_output!(identity_dir, ["rev-parse", @live]))
    end)
  end

  @doc false
  def with_recovery_law!(base_dir, load) do
    dir = identity_dir(base_dir)

    if merge_pending?(dir) do
      # Recovery needs the published law, never a partially merged working tree.
      # Export one pinned revision without touching the index or merge metadata.
      revision = git_output!(dir, ["rev-parse", @live])
      with_law_revision!(base_dir, revision, load)
    else
      load.(base_dir, nil)
    end
  end

  @doc false
  def with_law_revision!(base_dir, revision, load) do
    with_exported_identity!(identity_dir(base_dir), base_dir, revision, load)
  end

  defp with_exported_identity!(dir, scratch_parent, revision, load) do
    snapshot = Path.join(scratch_parent, ".identity-law-#{Tightbeam.Id.uuid4()}")
    tree = Path.join(snapshot, "identity")

    try do
      File.mkdir_p!(tree)
      File.chmod!(snapshot, 0o700)
      env = [{"GIT_INDEX_FILE", Path.join(snapshot, "index")}]
      export_law!(dir, ["read-tree", revision], env)
      export_law!(dir, ["checkout-index", "--all", "--prefix=#{tree}/"], env)
      load.(snapshot, revision)
    catch
      kind, reason ->
        stacktrace = __STACKTRACE__
        cleanup_failed_identity_export!(snapshot, kind, reason)
        :erlang.raise(kind, reason, stacktrace)
    else
      result ->
        File.rm_rf!(snapshot)
        result
    end
  end

  defp cleanup_failed_identity_export!(snapshot, kind, reason) do
    File.rm_rf!(snapshot)
  catch
    cleanup_kind, cleanup_reason ->
      stacktrace = __STACKTRACE__

      Logger.warning(
        "Published identity export cleanup failed (#{export_failure_summary(cleanup_kind, cleanup_reason)}); " <>
          "previous export failed (#{export_failure_summary(kind, reason)})"
      )

      :erlang.raise(cleanup_kind, cleanup_reason, stacktrace)
  end

  defp export_failure_summary(:error, %File.Error{reason: reason}) when is_atom(reason),
    do: "error File.Error/#{reason}"

  defp export_failure_summary(kind, reason), do: ErrorDiagnostic.log_summary(kind, reason)

  defp export_law!(dir, args, env) do
    case System.cmd("git", args, cd: dir, env: env, stderr_to_stdout: true) do
      {_output, 0} -> :ok
      {output, status} -> raise "published identity export failed (#{status}): #{output}"
    end
  end

  @doc "Read one archetype's complete immutable served snapshot."
  @spec snapshot!(String.t(), String.t(), harness()) :: snapshot()
  def snapshot!(base_dir, archetype_name, harness) do
    revision = live_revision!(base_dir)
    snapshot_at!(base_dir, revision, archetype_name, harness)
  end

  @doc "Read one archetype at an already-resolved publication OID."
  @spec snapshot_at!(String.t(), String.t(), String.t(), harness()) :: snapshot()
  def snapshot_at!(base_dir, revision, archetype_name, harness) do
    identity_dir = identity_dir(base_dir)

    # The operating manual is substrate-shipped (priv/guidance/operating-manual.md)
    # and served to every session, like operating-model.md below. An org tree that
    # carries its own operating-manual.md wins; otherwise the built-in fills the
    # name, so an explicit `#include "operating-manual.md"` resolves either way.
    # Absence of the shipped file is a broken install: File.read! raises.
    catalog = revision_catalog!(identity_dir, revision)

    {manifest_path, qualified_archetype_name} =
      archetype_manifest_at!(identity_dir, revision, archetype_name)

    manifest = git_show!(identity_dir, revision, manifest_path)

    archetype =
      manifest
      |> Archetypes.parse_manifest!(manifest_path)
      |> Map.put(:name, qualified_archetype_name)

    substrate_skills = MapSet.new(Tightbeam.Homes.baseline_skill_names())

    skills =
      archetype.skills
      |> Enum.reject(&MapSet.member?(substrate_skills, &1))
      |> Map.new(fn name ->
        {name, git_show!(identity_dir, revision, "skills/#{name}/SKILL.md")}
      end)

    archetype_render = Archetypes.guidance_render(archetype, catalog)
    bundle_context = available_bundle_context(archetype_name)

    root_parts =
      Enum.flat_map(@universal_roots, fn name ->
        if MapSet.member?(archetype_render.reachable_roots, name) do
          []
        else
          entry = required_catalog_entry!(catalog, name, revision)
          [Renderer.render!(entry.bytes, entry.path, catalog, universal_root: name).bytes]
        end
      end)

    guidance =
      ([archetype_render.bytes, bundle_context] ++ root_parts)
      |> Enum.reject(&is_nil/1)
      |> Enum.join("\n\n")
      |> then(&Harness.module!(harness).session_config(%{identity: true}, &1).guidance)

    case guidance
         |> String.split("\n")
         |> Enum.with_index(1)
         |> Enum.find(fn {line, _} -> String.starts_with?(line, "#include") end) do
      nil ->
        :ok

      {_line, line_number} ->
        raise Tightbeam.Identity.IncludeError,
          cause: :unrendered_directive,
          origin: "final-guidance:#{archetype_name}:#{harness}",
          path: "final-guidance",
          line: line_number,
          chain: []
    end

    %{
      revision: revision,
      render_contract: @render_contract,
      guidance_digest: sha256(guidance),
      archetype: archetype,
      guidance: guidance,
      skills: skills
    }
  end

  # Main's default archetype and the Tour Guide both offer a matching bundle
  # from this section; their guidance names it.
  defp available_bundle_context(archetype_name)
       when archetype_name in ["default", "tour-guide"] do
    bundles =
      available_bundles()
      |> Enum.map_join("\n\n", fn bundle ->
        phrases = Enum.map_join(bundle.phrases, "\n", &"- #{&1}")

        primary =
          if bundle.primary,
            do:
              "Primary: when more than one bundle fits the user's goal, offer this one first.\n",
            else: ""

        "### `#{bundle.name}`\n#{primary}Purpose: #{bundle.purpose}\nPhrases:\n#{phrases}"
      end)

    """
    ## Available kungfu bundles in this Tightbeam build

    Use these facts, composed from the installed build's shipped bundle manifests, to match a
    user's stated goal before any tool call.

    #{bundles}
    """
    |> String.trim()
  end

  defp available_bundle_context(_archetype_name), do: nil

  # A fragment the SUBSTRATE requires, which an org's tree may predate.
  #
  # `operating-model.md` is composed into every archetype's guidance by name, from
  # here rather than from the org's manifests, so an org seeded before it shipped
  # has a tree that cannot serve a session — and `init!` is a no-op once the repo
  # exists, so nothing brings it in on its own. `Map.fetch!` raised a KeyError that
  # named the key and then printed the entire fragment map: tens of kilobytes of
  # guidance prose in a message whose actionable content is one filename and one
  # verb.
  defp required_catalog_entry!(catalog, name, revision) do
    case Map.fetch(catalog, name) do
      {:ok, entry} ->
        entry

      :error ->
        raise ArgumentError,
              "identity revision #{revision} has no guidance/#{name}, which every " <>
                "archetype's guidance is composed with. This org was seeded before that " <>
                "fragment shipped. Repair with: tightbeam identity relearn"
    end
  end

  @doc """
  Materialize one immutable snapshot at the exact session cwd.

  Tight Beam owns only reserved `tightbeam__*` entries. Every provisioning
  reconciles that namespace and, only when cwd is itself a repo checkout,
  adds the single reserved exclusion to the repository's common git dir.
  """
  @spec materialize!(snapshot(), harness(), String.t()) :: snapshot()
  def materialize!(snapshot, harness, cwd) do
    Harness.module!(harness).materialize_skills(
      %{host_config: %{ssh: nil}, base_dir: cwd},
      cwd,
      snapshot
    )
  end

  @doc false
  def materialize_for_harness!(target, snapshot, cwd, relative_skills) do
    if target[:sandboxed] do
      names = relative_skills |> Path.split() |> Enum.scan(&Path.join(&2, &1))
      Tightbeam.Sandbox.unlink(target, cwd, names)
    end

    if Support.local?(target) do
      materialize_local!(snapshot, cwd, relative_skills)
      unless target[:sandboxed], do: maybe_exclude_materialized_skills(cwd, relative_skills)
      snapshot
    else
      stage_cwd =
        Path.join([
          target.base_dir,
          "staging",
          target.host_name,
          "session-identity",
          Map.fetch!(target, :session_key)
        ])

      try do
        materialize_local!(snapshot, stage_cwd, relative_skills)
        staged_skills = Path.join(stage_cwd, relative_skills)
        remote_skills = Path.join(cwd, relative_skills)
        exclude_pattern = Path.join(relative_skills, "#{@reserved_prefix}*")

        exclude =
          "root=$(git -C #{Support.shell_quote(cwd)} rev-parse --show-toplevel 2>/dev/null || true); " <>
            "if [ \"$root\" = #{Support.shell_quote(cwd)} ]; then " <>
            "exclude=$(git -C #{Support.shell_quote(cwd)} rev-parse --git-path info/exclude); " <>
            "mkdir -p \"$(dirname \"$exclude\")\"; " <>
            "grep -qxF #{Support.shell_quote(exclude_pattern)} \"$exclude\" 2>/dev/null || " <>
            "printf '%s\\n' #{Support.shell_quote(exclude_pattern)} >> \"$exclude\"; fi"

        script =
          "mkdir -p #{Support.shell_quote(remote_skills)}; " <>
            "find #{Support.shell_quote(remote_skills)} -mindepth 1 -maxdepth 1 -name 'tightbeam__*' -exec rm -rf {} +" <>
            if(target[:sandboxed], do: "", else: "; " <> exclude)

        Support.run!(
          target,
          ["ssh" | Support.ssh_opts()] ++
            [target.host_config.ssh, "sh", "-c", Support.shell_quote(script)]
        )

        Support.run!(target, [
          "rsync",
          "-a",
          "-e",
          Enum.join(["ssh" | Support.ssh_opts()], " "),
          staged_skills <> "/",
          "#{target.host_config.ssh}:#{remote_skills}/"
        ])

        snapshot
      after
        observe_identity_cleanup(File.rm_rf(stage_cwd), "remove materialization stage")
      end
    end
  end

  defp materialize_local!(snapshot, cwd, relative_skills) do
    skills_root = Path.join(cwd, relative_skills)
    File.mkdir_p!(skills_root)

    elected =
      Map.new(snapshot.skills, fn {name, body} ->
        directory = @reserved_prefix <> name
        target = Path.join(skills_root, directory)
        File.rm_rf!(target)
        File.mkdir_p!(target)
        File.write!(Path.join(target, "SKILL.md"), body, [:exclusive])
        {directory, true}
      end)

    skills_root
    |> File.ls!()
    |> Enum.filter(&String.starts_with?(&1, @reserved_prefix))
    |> Enum.reject(&Map.has_key?(elected, &1))
    |> Enum.each(fn entry -> File.rm_rf!(Path.join(skills_root, entry)) end)

    snapshot
  end

  @doc "Resolve live once, compose guidance, materialize skills, and return the snapshot."
  @spec provision!(String.t(), String.t(), harness(), String.t()) :: snapshot()
  def provision!(base_dir, archetype_name, harness, cwd) do
    revision = live_revision!(base_dir)

    provision_at!(base_dir, revision, archetype_name, harness, cwd)
  end

  @doc "Provision an already-stamped immutable revision."
  @spec provision_at!(String.t(), String.t(), String.t(), harness(), String.t()) :: snapshot()
  def provision_at!(base_dir, revision, archetype_name, harness, cwd) do
    base_dir
    |> snapshot_at!(revision, archetype_name, harness)
    |> materialize!(harness, cwd)
  end

  @doc "Customize one guidance fragment, manifest, or shared skill and publish it."
  @spec edit!(
          String.t(),
          String.t() | nil,
          :guidance
          | :manifest
          | :operating_manual
          | {:guidance, String.t()}
          | {:skill, String.t(), boolean()},
          binary() | nil,
          String.t()
        ) :: map()
  def edit!(base_dir, archetype, target, content, author) do
    init!(base_dir)
    dir = identity_dir(base_dir)
    require_clean_main!(dir)
    expected_prior = git_output!(dir, ["rev-parse", @live])
    path = edit_path(dir, archetype, target)
    previous = previous_target(path)

    fingerprint =
      try do
        apply_edit!(dir, path, target, content)
        validate_candidate_tree!(dir, expected_prior)
      rescue
        error ->
          restore_target!(path, previous)
          reraise error, __STACKTRACE__
      end

    git!(dir, ["add", "-A"])
    git!(dir, ["commit", "-m", edit_message(archetype, target)], author)
    candidate_result(dir, expected_prior, fingerprint)
  end

  @doc "Create a complete kungfu scaffold as one main commit and publish it."
  @spec scaffold!(String.t(), String.t(), [{String.t(), binary()}], String.t()) :: map()
  def scaffold!(base_dir, name, entries, author) do
    manifest_relative = Path.join(["kungfu", name, "manifest.toml"])
    manifest = entries |> Map.new() |> Map.fetch!(manifest_relative)
    _purpose = bundle_manifest!(manifest, manifest_relative).purpose

    init!(base_dir)
    dir = identity_dir(base_dir)

    case Enum.find(entries, fn {relative, _content} ->
           File.exists?(Path.join(dir, relative))
         end) do
      {relative, _content} ->
        raise ArgumentError, "kungfu scaffold target already exists: identity/#{relative}"

      nil ->
        :ok
    end

    require_clean_main!(dir)
    expected_prior = git_output!(dir, ["rev-parse", @live])

    paths =
      Enum.map(entries, fn {relative, content} ->
        path = Path.join(dir, relative)
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, content)
        path
      end)

    fingerprint =
      try do
        validate_candidate_tree!(dir, expected_prior)
      rescue
        error ->
          Enum.each(paths, &observe_identity_cleanup(File.rm(&1), "remove scaffold file"))
          reraise error, __STACKTRACE__
      end

    git!(dir, ["add", "-A", "--" | Enum.map(entries, &elem(&1, 0))])
    git!(dir, ["commit", "-m", "kungfu-scaffold: #{name}"], author)
    candidate_result(dir, expected_prior, fingerprint) |> Map.put(:paths, paths)
  end

  @typedoc "A kungfu bundle's files on this host; `source` is nil when Tightbeam ships it."
  @type bundle :: %{dir: String.t(), source: GithubSource.t() | nil}

  @doc """
  Learn one kungfu bundle and publish it: a shipped bundle by name, or a bundle
  hosted on GitHub by its source (see `Tightbeam.Identity.GithubSource`).
  Returns the bundle's name and its GitHub source, if any, with the result.
  """
  @spec learn_from!(String.t(), String.t(), String.t()) ::
          {String.t(), GithubSource.t() | nil,
           {:ok, map()} | {:noop, String.t()} | {:conflict, [String.t()]} | {:error, String.t()}}
  def learn_from!(base_dir, name_or_source, author) do
    if GithubSource.source?(name_or_source),
      do: learn_github!(base_dir, GithubSource.parse!(name_or_source), author),
      else: {name_or_source, nil, learn!(base_dir, name_or_source, author)}
  end

  defp learn_github!(base_dir, source, author) do
    init!(base_dir)
    dir = identity_dir(base_dir)

    learned =
      Enum.find_value(learned_bundle_names(dir), fn name ->
        recorded = read_receipt!(dir, "main", name).source
        if recorded && GithubSource.same_place?(recorded, source), do: {name, recorded}
      end)

    case learned do
      {name, recorded} when source.ref in [nil, recorded.ref] ->
        {name, recorded, {:noop, git_output!(dir, ["rev-parse", @live])}}

      {name, recorded} ->
        raise ArgumentError, already_learned_message(name, recorded, source)

      nil ->
        with_fetched_bundle(base_dir, source, fn name, bundle ->
          case receipt_at(dir, "main", name) do
            {:ok, receipt} ->
              raise ArgumentError, already_learned_message(name, receipt.source, source)

            :error ->
              {name, bundle.source, learn_bundle!(dir, name, bundle, author)}
          end
        end)
    end
  end

  defp already_learned_message(name, recorded, source) do
    from = if recorded, do: GithubSource.describe(recorded), else: "this Tightbeam build"

    "kungfu #{name} is already learned from #{from}; to switch it, run: " <>
      "tightbeam identity relearn #{GithubSource.describe(source)}"
  end

  defp with_fetched_bundle(base_dir, source, fun) do
    into = Path.join(System.tmp_dir!(), "tightbeam-kungfu-#{Tightbeam.Id.uuid4()}")

    try do
      {bundle_dir, source} = GithubSource.fetch!(source, base_dir, into)
      fun.(fetched_bundle_name!(bundle_dir, source), %{dir: bundle_dir, source: source})
    after
      observe_identity_cleanup(File.rm_rf(into), "remove fetched kungfu bundle")
    end
  end

  # A bundle's own files name its archetypes and rules `<bundle>.<name>`, so its
  # manifest's qualified root archetype gives the name it has to be installed
  # under, whatever its repository is called. Without one, its folder names it.
  defp fetched_bundle_name!(bundle_dir, source) do
    bytes = File.read!(Path.join(bundle_dir, "manifest.toml"))
    manifest = bundle_manifest!(bytes, "#{GithubSource.describe(source)} manifest.toml")

    name =
      case String.split(manifest.root_archetype, ".", parts: 2) do
        [name, _archetype] -> name
        [_unqualified] -> Path.basename(source.path || source.repo)
      end

    unless Regex.match?(~r/^[A-Za-z0-9][A-Za-z0-9_-]*$/, name) do
      raise ArgumentError,
            "#{GithubSource.describe(source)} has no usable kungfu name: #{inspect(name)}; " <>
              "set root_archetype to \"<bundle>.<archetype>\" in its manifest.toml"
    end

    name
  end

  @doc "Learn one shipped kungfu bundle and publish it."
  @spec learn!(String.t(), String.t(), String.t()) ::
          {:ok, map()}
          | {:noop, String.t()}
          | {:conflict, [String.t()]}
          | {:error, String.t()}
  def learn!(base_dir, name, author) do
    init!(base_dir)
    available = available_bundle_names()

    unless name in available do
      raise ArgumentError,
            "unknown kungfu bundle #{name}; available bundles: #{Enum.join(available, ", ")}"
    end

    learn_bundle!(identity_dir(base_dir), name, %{dir: bundle_dir(name), source: nil}, author)
  end

  defp learn_bundle!(dir, name, bundle, author) do
    case receipt_at(dir, "main", name) do
      {:ok, _receipt} ->
        {:noop, git_output!(dir, ["rev-parse", @live])}

      :error ->
        refuse_seed_owned_bundle_paths!(name, bundle.dir)
        require_clean_main!(dir)
        expected_prior = git_output!(dir, ["rev-parse", @live])
        upstream_prior = git_output!(dir, ["rev-parse", @upstream])
        product_base = product_base_info(dir, upstream_prior, expected_prior)
        learned = learned_bundle_names(dir)
        receipt = bundle_receipt(name, bundle)

        import_product_snapshot!(
          dir,
          learned ++ [name],
          if(bundle.source, do: %{name => bundle}, else: %{}),
          "learn: #{name}",
          product_base,
          expected_prior,
          upstream_prior
        )

        case merge_upstream(dir, "learn: #{name}", author, expected_prior, fn ->
               with :ok <- validate_learned_paths(dir, receipt) do
                 write_receipt!(dir, receipt)
               end
             end) do
          {:ok, revision} -> {:ok, revision}
          other -> other
        end
    end
  end

  @doc "Remove one learned kungfu bundle by its committed receipt."
  @spec unlearn!(String.t(), String.t(), String.t()) :: map()
  def unlearn!(base_dir, name, author) do
    init!(base_dir)
    dir = identity_dir(base_dir)
    receipt = read_receipt!(dir, "main", name)
    require_clean_main!(dir)
    expected_prior = git_output!(dir, ["rev-parse", @live])

    # A path another learned bundle also claims stays; that bundle still owns it.
    claimed_elsewhere =
      dir
      |> learned_bundle_names()
      |> List.delete(name)
      |> Enum.flat_map(&read_receipt!(dir, "main", &1).paths)
      |> MapSet.new()

    removable = Enum.reject(receipt.paths, &MapSet.member?(claimed_elsewhere, &1))

    originals =
      removable
      |> Enum.filter(&File.regular?(Path.join(dir, &1)))
      |> Map.new(fn relative ->
        path = Path.join(dir, relative)
        {relative, File.read!(path)}
      end)

    Enum.each(removable, fn relative ->
      observe_identity_cleanup(File.rm(Path.join(dir, relative)), "remove unlearned bundle file")
    end)

    receipt_path = receipt_path(name)
    receipt_bytes = File.read!(Path.join(dir, receipt_path))
    File.rm!(Path.join(dir, receipt_path))

    fingerprint =
      try do
        remove_empty_parent_dirs!(dir, [receipt_path | removable])
        validate_candidate_tree!(dir, expected_prior)
      rescue
        error ->
          Enum.each(Map.put(originals, receipt_path, receipt_bytes), fn {relative, bytes} ->
            path = Path.join(dir, relative)
            File.mkdir_p!(Path.dirname(path))
            File.write!(path, bytes)
          end)

          reraise error, __STACKTRACE__
      end

    git!(dir, ["add", "-A"])
    git!(dir, ["commit", "-m", "unlearn: #{name}"], author)
    candidate_result(dir, expected_prior, fingerprint)
  end

  @doc "Bundle-owned archetype names recorded by a learned receipt."
  @spec bundle_archetype_names!(String.t(), String.t()) :: [String.t()]
  def bundle_archetype_names!(base_dir, name) do
    bundle_archetype_names_at!(base_dir, "main", name)
  end

  @doc "Bundle-owned archetype names recorded by a learned receipt at `revision`."
  @spec bundle_archetype_names_at!(String.t(), String.t(), String.t()) :: [String.t()]
  def bundle_archetype_names_at!(base_dir, revision, name) do
    dir = identity_dir(base_dir)

    dir
    |> read_receipt!(revision, name)
    |> Map.fetch!(:paths)
    |> Enum.flat_map(fn path ->
      case Path.split(path) do
        ["archetypes", file] when is_binary(file) -> [file]
        ["kungfu", ^name, "archetypes", file] when is_binary(file) -> [file]
        _ -> []
      end
    end)
    |> Enum.filter(&String.ends_with?(&1, ".toml"))
    |> Enum.map(&Tightbeam.Identity.Provenance.qualify({:kungfu, name}, Path.rootname(&1)))
    |> Enum.sort()
  end

  @doc "Names of kungfu bundles shipped with this Tightbeam build."
  @spec available_bundle_names() :: [String.t()]
  def available_bundle_names do
    bundle_root_dir()
    |> File.ls!()
    |> Enum.filter(&File.dir?(Path.join(bundle_root_dir(), &1)))
    |> Enum.sort()
  end

  @doc """
  Kungfu bundles shipped with this Tightbeam build and their offer metadata, in
  offer order: a bundle whose manifest sets `primary = true` first, then by name.
  """
  @spec available_bundles() :: [
          %{
            name: String.t(),
            purpose: String.t(),
            phrases: [String.t()],
            root_archetype: String.t(),
            primary: boolean()
          }
        ]
  def available_bundles do
    available_bundle_names()
    |> Enum.map(fn name ->
      manifest =
        name
        |> bundle_dir()
        |> Path.join("manifest.toml")
        |> then(&bundle_manifest!(File.read!(&1), &1))

      %{
        name: name,
        purpose: manifest.purpose,
        phrases: manifest.phrases,
        root_archetype: manifest.root_archetype,
        primary: manifest.primary
      }
    end)
    |> Enum.sort_by(&{not &1.primary, &1.name})
  end

  defp bundle_manifest!(content, path) do
    manifest = Toml.decode!(content)
    purpose = Map.fetch!(manifest, "purpose")

    unless is_binary(purpose) and String.trim(purpose) != "" do
      raise ArgumentError, "kungfu manifest purpose must be non-empty prose: #{path}"
    end

    phrases =
      case Map.fetch(manifest, "phrases") do
        :error ->
          []

        {:ok, phrases} ->
          unless is_list(phrases) and phrases != [] and
                   Enum.all?(phrases, &(is_binary(&1) and String.trim(&1) != "")) do
            raise ArgumentError,
                  "kungfu manifest phrases must be a non-empty list of non-empty prose: #{path}"
          end

          phrases
      end

    primary = Map.get(manifest, "primary", false)

    unless is_boolean(primary) do
      raise ArgumentError, "kungfu manifest primary must be true or false: #{path}"
    end

    %{
      purpose: purpose,
      phrases: phrases,
      primary: primary,
      root_archetype: Map.fetch!(manifest, "root_archetype"),
      sentinels: sentinel_declarations!(Map.get(manifest, "sentinels", []), path),
      events: outside_events!(Map.get(manifest, "events", []), path)
    }
  end

  defp outside_events!(entries, path) when is_list(entries) do
    entries
    |> Enum.map(&sentinel_event!(&1, path, nil))
    |> unique_events!()
  end

  defp outside_events!(_entries, path),
    do: raise(ArgumentError, "events must be an array of tables: #{path}")

  defp unique_events!(events) do
    names = Enum.map(events, & &1.qualified)

    case names -- Enum.uniq(names) do
      [] -> events
      [duplicate | _] -> raise ArgumentError, "duplicate event #{duplicate}"
    end
  end

  defp manifest_events(manifest, bundle) do
    manifest.events ++
      Enum.flat_map(manifest.sentinels, fn sentinel ->
        Enum.map(sentinel.events, fn event ->
          Map.put(event, :qualified, "#{bundle}/#{sentinel.name}/#{event.name}")
        end)
      end)
  end

  @doc "The single event catalog, including declarations from ordinary scripts."
  def learned_events(base_dir) do
    dir = identity_dir(base_dir)
    revision = git_output!(dir, ["rev-parse", @live])

    learned_bundle_names(dir, revision)
    |> Enum.flat_map(fn bundle ->
      path = Path.join(["kungfu", bundle, "manifest.toml"])
      manifest = bundle_manifest!(git_show!(dir, revision, path), path)
      manifest_events(manifest, bundle)
    end)
    |> unique_events!()
    |> Enum.sort_by(& &1.qualified)
  end

  defp sentinel_declarations!(entries, path) when is_list(entries) do
    declarations = Enum.map(entries, &sentinel_declaration!(&1, path))
    names = Enum.map(declarations, & &1.name)

    case names -- Enum.uniq(names) do
      [] ->
        declarations

      duplicates ->
        raise ArgumentError, "kungfu manifest declares sentinel #{hd(duplicates)} twice: #{path}"
    end
  end

  defp sentinel_declarations!(_entries, path),
    do: raise(ArgumentError, "kungfu manifest sentinels must be an array of tables: #{path}")

  defp sentinel_declaration!(entry, path) when is_map(entry) do
    case Map.keys(entry) -- @sentinel_keys do
      [] ->
        :ok

      keys ->
        raise ArgumentError,
              "kungfu manifest sentinel has unknown keys #{Enum.join(Enum.sort(keys), ", ")}: #{path}"
    end

    name = Map.get(entry, "name")
    command = Map.get(entry, "command")
    requires = Map.get(entry, "requires")
    bundle = Path.basename(Path.dirname(path))

    unless is_binary(name) and Regex.match?(~r/^[A-Za-z0-9][A-Za-z0-9_-]*$/, name) do
      raise ArgumentError,
            "kungfu manifest sentinel name must match [A-Za-z0-9][A-Za-z0-9_-]*: #{path}"
    end

    unless bundle_relative_file?(command) and
             command not in [@bundle_setup_path | @bundle_doc_paths] do
      raise ArgumentError,
            "kungfu manifest sentinel #{name} command must be a file path inside the bundle: #{path}"
    end

    unless is_list(requires) and
             Enum.all?(requires, &(is_binary(&1) and Regex.match?(@env_name, &1))) do
      raise ArgumentError,
            "kungfu manifest sentinel #{name} requires must be a list of names matching [A-Z_][A-Z0-9_]*: #{path}"
    end

    %{
      name: name,
      command: command,
      requires: Enum.uniq(requires),
      events: sentinel_events!(Map.get(entry, "events", []), path, bundle, name)
    }
  end

  defp sentinel_declaration!(_entry, path),
    do: raise(ArgumentError, "kungfu manifest sentinels must be an array of tables: #{path}")

  defp sentinel_events!(events, path, bundle, sentinel) when is_list(events) do
    prefix = "#{bundle}/#{sentinel}"
    declarations = Enum.map(events, &sentinel_event!(&1, path, prefix))
    names = Enum.map(declarations, & &1.name)

    case names -- Enum.uniq(names) do
      [] ->
        declarations

      duplicates ->
        name = hd(duplicates)
        raise ArgumentError, "duplicate event #{prefix}/#{name} in sentinel #{prefix}: #{path}"
    end
  end

  defp sentinel_events!(_events, path, bundle, sentinel),
    do:
      raise(
        ArgumentError,
        "events for sentinel #{bundle}/#{sentinel} must be an array of tables: #{path}"
      )

  defp sentinel_event!(entry, path, prefix) when is_map(entry) do
    name = Map.get(entry, "name")

    event_ref =
      if is_nil(prefix), do: name || "<unnamed>", else: "#{prefix}/#{name || "<unnamed>"}"

    case Map.keys(entry) -- @sentinel_event_keys do
      [] ->
        :ok

      keys ->
        raise ArgumentError,
              "event #{event_ref} has unknown keys #{Enum.join(Enum.sort(keys), ", ")}: #{path}"
    end

    unless is_binary(name) and Regex.match?(~r/^[A-Za-z0-9][A-Za-z0-9_.\/-]*$/, name) do
      raise ArgumentError,
            "event #{event_ref} name must contain letters, digits, dots, slashes, underscores or hyphens: #{path}"
    end

    description = Map.get(entry, "description")

    unless is_binary(description) and String.trim(description) != "" do
      raise ArgumentError, "event #{event_ref} description must be non-empty: #{path}"
    end

    details = sentinel_event_details!(Map.get(entry, "details"), path, event_ref)
    detail_names = Enum.map(details, & &1.name)

    case detail_names -- Enum.uniq(detail_names) do
      [] ->
        :ok

      duplicates ->
        duplicate = hd(duplicates)
        raise ArgumentError, "event #{event_ref} has duplicate detail #{duplicate}: #{path}"
    end

    event = %{name: name, qualified: event_ref, description: description, details: details}

    case Map.fetch(entry, "witness") do
      :error ->
        event

      {:ok, witness} ->
        Map.put(event, :witness, sentinel_event_witness!(witness, event, prefix, path))
    end
  end

  # A witness event carries one typed observation; its details are fixed so the
  # gateway, not a payload search, decides what the observation says.
  defp sentinel_event_witness!(witness, event, prefix, path) do
    cond do
      is_nil(prefix) ->
        raise ArgumentError,
              "event #{event.qualified} declares a witness but only a sentinel's events can: #{path}"

      witness not in Tightbeam.SentinelEvidence.witness_types() ->
        raise ArgumentError,
              "event #{event.qualified} witness must be one of " <>
                Enum.join(Tightbeam.SentinelEvidence.witness_types(), ", ") <> ": #{path}"

      Enum.sort(Enum.map(event.details, & &1.name)) != ["scope", "witness"] ->
        raise ArgumentError,
              "event #{event.qualified} declares a witness, so its details must be exactly scope and witness: #{path}"

      true ->
        witness
    end
  end

  defp sentinel_event!(entry, path, prefix),
    do: raise(ArgumentError, "event entry for sentinel #{prefix} must be a table: #{path}")

  defp sentinel_event_details!(details, path, event_ref)
       when is_list(details) and details != [] do
    Enum.map(details, fn detail -> sentinel_event_detail!(detail, path, event_ref) end)
  end

  defp sentinel_event_details!(_details, path, event_ref),
    do: raise(ArgumentError, "event #{event_ref} must declare one or more details: #{path}")

  defp sentinel_event_detail!(detail, path, event_ref) when is_map(detail) do
    name = Map.get(detail, "name")
    detail_ref = if is_binary(name), do: name, else: "<unnamed>"

    case Map.keys(detail) -- @sentinel_event_detail_keys do
      [] ->
        :ok

      keys ->
        raise ArgumentError,
              "event #{event_ref} detail #{detail_ref} has unknown keys #{Enum.join(Enum.sort(keys), ", ")}: #{path}"
    end

    unless is_binary(name) and Regex.match?(~r/^[A-Za-z0-9][A-Za-z0-9_-]*$/, name) do
      raise ArgumentError,
            "event #{event_ref} detail name #{detail_ref} must match [A-Za-z0-9][A-Za-z0-9_-]*: #{path}"
    end

    description = Map.get(detail, "description")

    unless is_binary(description) and String.trim(description) != "" do
      raise ArgumentError,
            "event #{event_ref} detail #{name} description must be non-empty: #{path}"
    end

    %{name: name, description: description}
  end

  defp sentinel_event_detail!(_detail, path, event_ref),
    do: raise(ArgumentError, "event #{event_ref} detail must be a table: #{path}")

  defp bundle_relative_file?(relative) when is_binary(relative) do
    segments = String.split(relative, "/")

    Path.type(relative) == :relative and
      Enum.all?(
        segments,
        &(&1 not in ["", ".", ".."] and Regex.match?(~r/^[A-Za-z0-9_.-]+$/, &1))
      )
  end

  defp bundle_relative_file?(_relative), do: false

  @doc """
  Sentinels declared by the learned bundles of the published identity.

  Each command path is the bundle-namespaced file at `revision`; the supervisor
  runs exactly those bytes.
  """
  @spec learned_sentinels(String.t()) :: %{
          revision: String.t(),
          sentinels: [
            %{
              bundle: String.t(),
              name: String.t(),
              qualified: String.t(),
              command_path: String.t(),
              requires: [String.t()],
              events: [map()]
            }
          ]
        }
  def learned_sentinels(base_dir) do
    dir = identity_dir(base_dir)
    revision = git_output!(dir, ["rev-parse", @live])

    sentinels =
      Enum.flat_map(learned_bundle_names(dir, revision), fn bundle ->
        try do
          for sentinel <- live_bundle_sentinels(dir, revision, bundle) do
            %{
              bundle: bundle,
              name: sentinel.name,
              qualified: "#{bundle}/#{sentinel.name}",
              command_path: Path.join(["kungfu", bundle, sentinel.command]),
              requires: sentinel.requires,
              events:
                Enum.map(sentinel.events, fn event ->
                  Map.merge(event, %{qualified: "#{bundle}/#{sentinel.name}/#{event.name}"})
                end)
            }
          end
        rescue
          error ->
            Logger.warning("sentinel bundle #{bundle} unavailable: #{Exception.message(error)}")
            []
        end
      end)

    %{revision: revision, sentinels: sentinels}
  end

  @doc """
  One bundle's setup source: whether the published identity has it learned, its
  published `setup.md` text, and the sentinels the shipped bundle declares, so a
  bundle learned before it shipped a sentinel can say one awaits `identity relearn`.
  """
  @spec bundle_setup_source(String.t(), String.t()) :: %{
          learned: boolean(),
          setup_text: String.t() | nil,
          shipped_sentinels: [String.t()]
        }
  def bundle_setup_source(base_dir, name) do
    validate_name!(name)
    dir = identity_dir(base_dir)
    revision = git_output!(dir, ["rev-parse", @live])
    learned = name in learned_bundle_names(dir, revision)
    setup_path = Path.join(["kungfu", name, @bundle_setup_path])

    shipped =
      if shipped_bundle?(dir, revision, name) do
        manifest_path = Path.join(bundle_dir(name), "manifest.toml")
        bundle_manifest!(File.read!(manifest_path), manifest_path).sentinels
      else
        []
      end

    %{
      learned: learned,
      setup_text:
        if(learned and path_exists_at?(dir, revision, setup_path),
          do: git_show_bytes!(dir, revision, setup_path)
        ),
      shipped_sentinels: Enum.map(shipped, & &1.name)
    }
  end

  @doc "Read a published file without initializing or changing the identity tree."
  def published_file_bytes!(base_dir, path),
    do: revision_file_bytes!(base_dir, @live, path)

  @doc "The exact bytes of a file in the published identity at `revision`."
  @spec revision_file_bytes!(String.t(), String.t(), String.t()) :: binary()
  def revision_file_bytes!(base_dir, revision, path),
    do: git_show_bytes!(identity_dir(base_dir), revision, path)

  @doc false
  @spec revision_file_bytes(String.t(), String.t(), String.t()) ::
          {:ok, binary()} | {:error, non_neg_integer(), String.t()}
  def revision_file_bytes(base_dir, revision, path),
    do: git_show_bytes(identity_dir(base_dir), revision, path)

  defp live_bundle_sentinels(dir, revision, bundle) do
    manifest_path = Path.join(["kungfu", bundle, "manifest.toml"])

    if path_exists_at?(dir, revision, manifest_path) do
      bundle_manifest!(git_show!(dir, revision, manifest_path), manifest_path).sentinels
    else
      []
    end
  end

  @doc """
  Import the current seed and learned bundle snapshots, then merge them into main.

  A bundle learned from GitHub is fetched again from its recorded source.
  `new_source` moves one learned bundle to another ref or repository. A recorded
  source that cannot be fetched keeps the files it was last imported with, and
  `relearn_sources/2` says why.
  """
  @spec relearn!(String.t(), String.t(), String.t() | nil) ::
          {:ok, map()} | {:conflict, [String.t()]} | {:error, String.t()}
  def relearn!(base_dir, author, new_source \\ nil) do
    init!(base_dir)
    dir = identity_dir(base_dir)

    if grandfather_receipt_pending?(dir) do
      raise ArgumentError,
            "identity relearn is unavailable while the agentic-engineering grandfather receipt mint is pending"
    end

    require_clean_main!(dir)
    new_source = new_source && GithubSource.parse!(new_source)

    with_relearn_bundles(base_dir, dir, new_source, fn fetched ->
      expected_prior = git_output!(dir, ["rev-parse", @live])
      upstream_prior = git_output!(dir, ["rev-parse", @upstream])
      product_base = product_base_info(dir, upstream_prior, expected_prior)
      learned = learned_bundle_names(dir)
      names = ["neutral-identity" | learned]
      message = "relearn: #{Enum.join(names, ", ")}"

      import_product_snapshot!(
        dir,
        learned,
        fetched,
        message,
        product_base,
        expected_prior,
        upstream_prior
      )

      merge_upstream(dir, message, author, expected_prior, fn ->
        refresh_receipts!(dir, learned)
      end)
    end)
  end

  defp with_relearn_bundles(base_dir, dir, nil, fun),
    do: with_recorded_bundles(base_dir, recorded_sources(dir), %{}, fun)

  defp with_relearn_bundles(base_dir, dir, new_source, fun) do
    with_fetched_bundle(base_dir, new_source, fn name, bundle ->
      unless name in learned_bundle_names(dir) do
        raise ArgumentError,
              "kungfu #{name} is not learned; run: tightbeam learn #{GithubSource.describe(new_source)}"
      end

      others = Enum.reject(recorded_sources(dir), fn {other, _source} -> other == name end)
      with_recorded_bundles(base_dir, others, %{name => bundle}, fun)
    end)
  end

  defp recorded_sources(dir) do
    for name <- learned_bundle_names(dir),
        source = read_receipt!(dir, "main", name).source,
        do: {name, source}
  end

  # Each fetched bundle's files last until `fun` returns. One that cannot be
  # fetched is carried as its reason, so the others still update.
  defp with_recorded_bundles(_base_dir, [], fetched, fun), do: fun.(fetched)

  defp with_recorded_bundles(base_dir, [{name, source} | rest], fetched, fun) do
    into = Path.join(System.tmp_dir!(), "tightbeam-kungfu-#{Tightbeam.Id.uuid4()}")

    try do
      bundle =
        try do
          {bundle_dir, fetched_source} = GithubSource.fetch!(source, base_dir, into)

          case fetched_bundle_name!(bundle_dir, fetched_source) do
            ^name -> %{dir: bundle_dir, source: fetched_source}
            other -> %{kept: "its manifest now names it #{other}", source: source}
          end
        rescue
          error -> %{kept: Exception.message(error), source: source}
        end

      with_recorded_bundles(base_dir, rest, Map.put(fetched, name, bundle), fun)
    after
      observe_identity_cleanup(File.rm_rf(into), "remove fetched kungfu bundle")
    end
  end

  @doc "Where a relearn candidate's GitHub bundles came from, and why any was kept as it was."
  @spec relearn_sources(String.t(), String.t()) :: [map()]
  def relearn_sources(base_dir, candidate_revision) do
    case product_snapshot_for_candidate(identity_dir(base_dir), candidate_revision) do
      {_incoming, metadata} -> source_results(metadata)
      nil -> []
    end
  end

  defp source_results(metadata) do
    metadata
    |> Map.get("kungfu_sources", %{})
    |> Enum.sort()
    |> Enum.map(fn {name, recorded} ->
      %{kungfu: name, source: public_source(recorded["source"])}
      |> Map.merge(
        case recorded do
          %{"kept" => reason} -> %{state: "kept", reason: reason}
          _ -> %{state: "fetched"}
        end
      )
    end)
  end

  @doc "A GitHub source as command results show it."
  @spec public_source(map()) :: map()
  def public_source(source), do: Map.reject(source, fn {_key, value} -> is_nil(value) end)

  @doc "Abort a conflicted re-learn without moving live."
  @spec abort_relearn!(String.t()) :: :ok
  def abort_relearn!(base_dir) do
    dir = identity_dir(base_dir)
    require_conflict!(dir)
    incoming = git_output!(dir, ["rev-parse", "MERGE_HEAD"])
    git!(dir, ["merge", "--abort"])
    delete_product_incoming!(dir, incoming)
    :ok
  end

  @doc "Commit operator-resolved conflicts and publish live."
  @spec resolve_relearn!(String.t(), String.t()) :: map()
  def resolve_relearn!(base_dir, author) do
    dir = identity_dir(base_dir)
    require_conflict!(dir)

    case conflict_paths(dir) do
      [] -> :ok
      paths -> raise ArgumentError, "unresolved identity conflicts: #{Enum.join(paths, ", ")}"
    end

    refresh_receipts_for_merge!(dir, merge_subject(dir))
    git!(dir, ["add", "-A"])
    expected_prior = git_output!(dir, ["rev-parse", @live])
    fingerprint = validate_candidate_tree!(dir, expected_prior)

    git!(dir, ["commit", "--no-edit"], author)
    candidate_result(dir, expected_prior, fingerprint)
  end

  @doc "Report publication and conflict truth without mutation."
  @spec status(String.t()) :: map()
  def status(base_dir) do
    dir = identity_dir(base_dir)
    live = live_revision!(base_dir)
    source = git_output!(dir, ["rev-parse", "main"])
    conflicts = conflict_paths(dir)
    missing = missing_installed_kungfu(base_dir, live)

    result = %{
      live_revision: live,
      source_revision: source,
      source_notice: source_notice(dir, source, live),
      missing_installed_kungfu: missing,
      missing_installed_kungfu_notice: format_missing_installed_kungfu_notice(missing),
      state: if(conflicts == [], do: :ready, else: :relearn_conflicted),
      conflicting_paths: conflicts
    }

    Map.merge(result, relearn_conflict_details(base_dir))
  end

  @doc "Missing shipped paths and named rules for bundles learned into the live identity."
  def missing_installed_kungfu(base_dir, revision \\ nil) do
    dir = identity_dir(base_dir)
    revision = revision || live_revision!(base_dir)

    learned_bundle_names(dir, revision)
    |> Enum.filter(&shipped_bundle?(dir, revision, &1))
    |> Enum.flat_map(fn name ->
      bundle_entries(name, bundle_dir(name))
      |> Enum.flat_map(fn {path, shipped_bytes} ->
        if path_exists_at?(dir, revision, path) do
          missing_rule_names(path, shipped_bytes, git_show_bytes!(dir, revision, path))
        else
          [path]
        end
      end)
    end)
    |> Enum.uniq()
    |> Enum.sort()
  rescue
    error ->
      Logger.warning("Installed kungfu comparison failed (#{inspect(error.__struct__)})")
      ["installed kungfu comparison unavailable"]
  end

  @doc false
  def missing_installed_kungfu_notice(base_dir, revision \\ nil) do
    base_dir |> missing_installed_kungfu(revision) |> format_missing_installed_kungfu_notice()
  end

  defp format_missing_installed_kungfu_notice(missing) do
    case missing do
      [] ->
        nil

      paths ->
        "Installed kungfu is missing or unreadable in the live identity: " <>
          Enum.join(paths, ", ") <> ". Run `tightbeam identity relearn` to install it."
    end
  end

  defp missing_rule_names(path, shipped, live) do
    if law_file_path?(path) do
      shipped = Toml.decode!(shipped)
      live = Toml.decode!(live)

      for kind <- ~w(rule policy reaction statute),
          entry <- Map.get(shipped, kind, []),
          name = Map.get(entry, "name"),
          is_binary(name),
          not Enum.any?(Map.get(live, kind, []), &(Map.get(&1, "name") == name)),
          do: "#{path} (#{kind} #{name})"
    else
      []
    end
  rescue
    error ->
      Logger.warning("Live rule entry inspection failed (#{inspect(error.__struct__)})")
      ["#{path} (live rule entries could not be inspected)"]
  end

  defp law_file_path?(path) do
    case Path.split(path) do
      [kind | _] when kind in ["rules", "rails"] -> true
      ["kungfu", _name, kind | _] when kind in ["rules", "rails"] -> true
      _ -> false
    end
  end

  # A commit on the identity source (main) is not live until it is published.
  defp source_notice(_dir, revision, revision), do: nil

  defp source_notice(dir, source, live) do
    head = "Identity source (main, #{source}) is not the live revision (#{live}): " <> @not_live

    case System.cmd("git", ["merge-base", "--is-ancestor", live, source], cd: dir) do
      {_output, 0} ->
        head <> " " <> @publish_step

      _ ->
        head <>
          " Main does not descend from live, so publication is refused until it does. " <>
          @publish_step_later
    end
  end

  defp unpublished_message(live) do
    "Not published: the live revision is unchanged (#{live}); nothing changed live. " <>
      "The commit exists on the identity source (main) only, and publication needs main " <>
      "to descend from live; `tightbeam identity status` compares them. " <> @publish_step_later
  end

  @doc "Explain relearn conflicts whose prior product base could not be proven."
  @spec provenance_conflicts(String.t()) :: [map()]
  def provenance_conflicts(base_dir), do: provenance_conflicts_at_merge(identity_dir(base_dir))

  @doc false
  def relearn_conflict_details(base_dir) do
    dir = identity_dir(base_dir)

    case pending_product_snapshot(dir) do
      nil ->
        %{provenance_conflicts: []}

      {incoming, metadata} ->
        %{
          provenance_conflicts: Map.get(metadata, "provenance_conflicts", []),
          kungfu_sources: source_results(metadata),
          path_dispositions: product_dispositions(dir, incoming, metadata, nil),
          resolution: %{
            instructions:
              "The published identity is unchanged. Run the chosen Git commands on the gateway host, then publish after resolving every conflicted file.",
            publish: "tightbeam identity relearn --resolve",
            abort: "tightbeam identity relearn --abort"
          }
        }
    end
  end

  @doc false
  def relearn_dispositions(base_dir, candidate_revision) do
    dir = identity_dir(base_dir)

    case product_snapshot_for_candidate(dir, candidate_revision) do
      {incoming, metadata} -> product_dispositions(dir, incoming, metadata, candidate_revision)
      nil -> []
    end
  end

  defp identity_dir(base_dir), do: Path.join(base_dir, "identity")

  defp seed_dir do
    Application.get_env(
      :tightbeam,
      :identity_seed_dir,
      Application.app_dir(:tightbeam, "priv/seed")
    )
  end

  defp bundle_root_dir do
    Application.get_env(
      :tightbeam,
      :kungfu_bundle_root_dir,
      Application.app_dir(:tightbeam, "priv/kungfu")
    )
  end

  defp bundle_dir("agentic-engineering") do
    Application.get_env(
      :tightbeam,
      :identity_source_dir,
      Path.join(bundle_root_dir(), "agentic-engineering")
    )
  end

  defp bundle_dir(name), do: Path.join(bundle_root_dir(), name)

  defp replace_with_entries!(identity_dir, entries) do
    identity_dir
    |> File.ls!()
    |> Enum.reject(&(&1 == ".git"))
    |> Enum.each(&File.rm_rf!(Path.join(identity_dir, &1)))

    Enum.each(entries, fn {relative, bytes} ->
      destination = Path.join(identity_dir, relative)
      File.mkdir_p!(Path.dirname(destination))
      File.write!(destination, bytes)
    end)
  end

  defp seed_entries(seed \\ :neutral)
  defp seed_entries(:neutral), do: source_entries(seed_dir())

  defp seed_entries(:tour_guide) do
    overlay = Application.app_dir(:tightbeam, "priv/tour-guide-seed")

    seed_entries(:neutral)
    |> Map.new()
    |> Map.merge(Map.new(source_entries(overlay)))
    |> Enum.sort()
  end

  defp product_seed(dir, %{previous_baseline: baseline}) do
    # The product baseline records the initial seed choice independently of org edits.
    if baseline && tree_entry(dir, baseline, @tour_guide_seed_path),
      do: :tour_guide,
      else: :neutral
  end

  defp product_guidance_entries do
    manual =
      case Application.get_env(:tightbeam, :identity_product_guidance_dir) do
        nil -> Map.fetch!(Archetypes.builtin_fragments(), "operating-manual.md")
        guidance_dir -> File.read!(Path.join(guidance_dir, "operating-manual.md"))
      end

    [{"guidance/operating-manual.md", manual}]
  end

  defp source_entries(root), do: source_entries(root, "")

  defp source_entries(root, relative) do
    root
    |> Path.join(relative)
    |> File.ls!()
    |> Enum.sort()
    |> Enum.flat_map(fn entry ->
      child_relative = if relative == "", do: entry, else: Path.join(relative, entry)
      child = Path.join(root, child_relative)

      if File.dir?(child) do
        source_entries(root, child_relative)
      else
        [{child_relative, File.read!(child)}]
      end
    end)
  end

  defp bundle_entries(name, bundle) do
    commands = bundle_sentinel_commands!(name, bundle)
    namespaced = [@bundle_setup_path | @bundle_doc_paths] ++ commands

    bundle
    |> source_entries()
    |> Enum.map(fn {relative, bytes} ->
      destination =
        if relative in namespaced or bundle_item_path?(relative),
          do: Path.join(["kungfu", name, relative]),
          else: relative

      {destination, bytes}
    end)
  end

  defp bundle_item_path?(relative) do
    case Path.split(relative) do
      [kind | _] when kind in ["archetypes", "rules", "rails"] -> true
      _ -> false
    end
  end

  # Declared sentinel commands, each checked to be a file the bundle ships.
  defp bundle_sentinel_commands!(name, bundle) do
    manifest_path = Path.join(bundle, "manifest.toml")
    manifest = bundle_manifest!(File.read!(manifest_path), manifest_path)

    Enum.map(manifest.sentinels, fn sentinel ->
      unless File.regular?(Path.join(bundle, sentinel.command)) do
        raise ArgumentError,
              "kungfu bundle #{name} declares sentinel #{sentinel.name} command " <>
                "#{sentinel.command}, which the bundle does not ship"
      end

      sentinel.command
    end)
  end

  # A repository holds files that are not kungfu, such as a README or a license.
  # Only the folders every bundle shares land beside the organization's own; the
  # rest stays under kungfu/<name>, and dotfiles are the repository's. A bundle
  # copied out of an organization carries that organization's receipt; this one
  # writes its own.
  defp fetched_bundle_entries(name, bundle) do
    _checked = bundle_sentinel_commands!(name, bundle)

    for {relative, bytes} <- source_entries(bundle),
        [top | _] = Path.split(relative),
        not String.starts_with?(top, "."),
        relative != "installed.toml" do
      if top in @shared_bundle_dirs,
        do: {relative, bytes},
        else: {Path.join(["kungfu", name, relative]), bytes}
    end
  end

  defp entries_of(name, %{dir: dir, source: nil}), do: bundle_entries(name, dir)
  defp entries_of(name, %{dir: dir}), do: fetched_bundle_entries(name, dir)

  defp bundle_receipt(name, bundle) do
    %{
      name: name,
      paths: entries_of(name, bundle) |> Enum.map(&elem(&1, 0)) |> Enum.sort(),
      source: bundle.source
    }
  end

  # Whether a bundle's files come from this build: it ships one by that name, and
  # the organization did not learn that name from GitHub.
  defp shipped_bundle?(dir, revision, name) do
    name in available_bundle_names() and
      case receipt_at(dir, revision, name) do
        {:ok, %{source: source}} -> is_nil(source)
        :error -> true
      end
  end

  defp product_base_info(dir, upstream_prior, expected_live) do
    previous_baseline = optional_ref_oid(dir, @product_baseline)
    upstream_paths = tree_paths(dir, upstream_prior)

    baseline =
      if previous_baseline && ancestor?(dir, previous_baseline, expected_live),
        do: previous_baseline

    recovered =
      if baseline == upstream_prior do
        {:baseline, baseline}
      else
        legacy = recover_legacy_product_base(dir, upstream_prior, expected_live)
        legacy_oid = if legacy, do: elem(legacy, 1)

        cond do
          is_nil(baseline) -> legacy
          legacy_oid && legacy_oid != baseline && ancestor?(dir, baseline, legacy_oid) -> legacy
          true -> {:baseline, baseline}
        end
      end

    {oid, source, unknown_paths} =
      case recovered do
        {:baseline, revision} ->
          unknown_product_paths =
            Enum.filter(@product_path_overrides, &is_nil(tree_entry(dir, revision, &1)))

          {revision, "product-baseline-ref", unknown_product_paths}

        {:published_snapshot, revision} ->
          {revision, "published-product-snapshot", []}

        {:legacy, revision, unknown_seed_paths} ->
          {revision, "legacy-upstream-history",
           Enum.uniq(unknown_seed_paths ++ @product_path_overrides)}

        nil ->
          {nil, "historical-base-unavailable",
           upstream_paths ++ @seed_owned_paths ++ @product_path_overrides}
      end

    product_paths =
      (if(oid, do: tree_paths(dir, oid), else: []) ++
         upstream_paths ++
         @seed_owned_paths ++
         @product_path_overrides)
      |> Enum.uniq()
      |> Enum.sort()

    %{
      oid: oid,
      source: source,
      unknown_paths: Enum.uniq(unknown_paths),
      product_paths: product_paths,
      previous_baseline: previous_baseline
    }
  end

  defp recover_legacy_product_base(dir, upstream, live) do
    case latest_upstream_ancestor(dir, upstream, live) do
      nil ->
        nil

      revision ->
        if product_snapshot_metadata_if_present(dir, revision) do
          {:published_snapshot, revision}
        else
          seed_source = legacy_seed_source(dir, revision)
          seed_root = neutral_seed_root(dir, seed_source)
          seed_paths = Enum.map(seed_entries(), &elem(&1, 0))

          # Older imports copied these paths from org main. A namespacing
          # migration transforms the upstream tree, so prove its seed entries
          # against the input tree before using the migrated bytes as the base.
          unknown_seed_paths =
            Enum.reject(seed_paths, fn path ->
              seed_root && tree_entry(dir, seed_source, path) == tree_entry(dir, seed_root, path)
            end)

          {:legacy, revision, unknown_seed_paths}
        end
    end
  end

  defp legacy_seed_source(dir, upstream) do
    case git_output!(dir, ["show", "-s", "--format=%s", upstream]) do
      "identity: namespace upstream rail baseline" ->
        git_output!(dir, ["rev-parse", "#{upstream}^1"])

      _ ->
        upstream
    end
  end

  defp latest_upstream_ancestor(dir, upstream, live) do
    # Prior imports reached live as merge parents. A repair that simply pointed
    # the upstream ref at org main did not establish a product baseline.
    product_parents =
      dir
      |> git_output!(["rev-list", "--first-parent", "--merges", "--parents", live])
      |> String.split("\n", trim: true)
      |> Enum.flat_map(fn merge -> String.split(merge, " ") |> Enum.drop(2) end)
      |> MapSet.new()

    roots =
      dir
      |> git_output!(["rev-list", "--max-parents=0", live])
      |> String.split("\n", trim: true)
      |> Enum.filter(fn root ->
        git_output!(dir, ["show", "-s", "--format=%s", root]) in [
          "seed: neutral-identity",
          "learn: agentic-engineering"
        ]
      end)

    published = Enum.into(roots, product_parents)

    dir
    |> git_output!(["rev-list", "--first-parent", upstream])
    |> String.split("\n", trim: true)
    |> Enum.find(&MapSet.member?(published, &1))
  end

  defp ancestor?(dir, possible_ancestor, revision) do
    case System.cmd("git", ["merge-base", "--is-ancestor", possible_ancestor, revision], cd: dir) do
      {_output, 0} -> true
      {_output, _status} -> false
    end
  end

  defp optional_ref_oid(dir, ref) do
    full_ref = "refs/heads/#{ref}"

    case System.cmd("git", ["rev-parse", "--verify", "--quiet", full_ref],
           cd: dir,
           stderr_to_stdout: true
         ) do
      {oid, 0} -> String.trim(oid)
      {_output, 1} -> nil
      {output, status} -> raise "git rev-parse #{full_ref} failed (#{status}): #{output}"
    end
  end

  defp tree_paths(dir, revision) do
    git_output!(dir, ["ls-tree", "-r", "-z", "--name-only", revision])
    |> String.split(<<0>>, trim: true)
  end

  defp tree_entry(dir, revision, path) do
    case System.cmd("git", ["ls-tree", "-r", "-z", revision, "--", ":(literal)#{path}"],
           cd: dir,
           stderr_to_stdout: true
         ) do
      {output, 0} ->
        case String.split(output, <<0>>, trim: true) do
          [entry | _] ->
            case String.split(entry, "\t", parts: 2) do
              [header, ^path] ->
                case String.split(header, " ", trim: true) do
                  [mode, "blob", oid] -> {mode, oid}
                  [mode, "commit", oid] -> {mode, oid}
                  _ -> nil
                end

              _ ->
                nil
            end

          [] ->
            nil
        end

      {output, status} ->
        raise "git ls-tree failed (#{status}): #{output}"
    end
  end

  defp describe_tree_entry(nil), do: %{"present" => false}

  defp describe_tree_entry({mode, oid}),
    do: %{"present" => true, "mode" => mode, "oid" => oid}

  defp delete_product_incoming!(dir, expected) do
    case optional_ref_oid(dir, @product_incoming) do
      ^expected -> git!(dir, ["update-ref", "-d", "refs/heads/#{@product_incoming}", expected])
      _ -> :ok
    end
  end

  defp git_output_bytes!(dir, args) do
    case System.cmd("git", args, cd: dir, stderr_to_stdout: true) do
      {output, 0} -> output
      {output, status} -> raise "git #{Enum.join(args, " ")} failed (#{status}): #{output}"
    end
  end

  defp git_input!(dir, args, input) do
    # Port.command/2 only sends iodata; it cannot signal EOF to Git. Keep the
    # supported commands fixed and redirect a private file so Git reads the
    # complete transaction, observes EOF, and returns its real exit status.
    command =
      case args do
        ["update-index", "-z", "--index-info"] -> "git update-index -z --index-info"
        ["update-ref", "--stdin"] -> "git update-ref --stdin"
        _ -> raise ArgumentError, "unsupported git stdin command: #{inspect(args)}"
      end

    input_name = ".tightbeam-git-input-#{System.unique_integer([:positive, :monotonic])}"
    input_path = Path.join(dir, input_name)
    File.write!(input_path, input, [:binary, :exclusive])

    try do
      case System.shell("#{command} < #{input_name}",
             cd: dir,
             stderr_to_stdout: true
           ) do
        {_output, 0} ->
          :ok

        {output, status} ->
          raise "git #{Enum.join(args, " ")} failed (#{status}): #{output}"
      end
    after
      observe_identity_cleanup(File.rm(input_path), "remove Git input")
    end
  end

  defp import_product_snapshot!(
         dir,
         bundle_names,
         github,
         message,
         product_base,
         expected_live,
         upstream_prior
       ) do
    {imported, retained} =
      Enum.split_with(bundle_names, fn name ->
        case github do
          %{^name => bundle} -> not Map.has_key?(bundle, :kept)
          _ -> shipped_bundle?(dir, "main", name)
        end
      end)

    imported =
      Enum.map(imported, &{&1, Map.get(github, &1, %{dir: bundle_dir(&1), source: nil})})

    retained_files = Enum.flat_map(retained, &retained_bundle_files(dir, &1, product_base.oid))

    handoff_policy =
      unless path_exists_at?(dir, "main", @handoff_seed_path), do: missing_handoff_policy(dir)

    # Retained files come first, so an imported bundle's bytes win on a shared path.
    entries =
      seed_entries(product_seed(dir, product_base)) ++
        Enum.map(retained_files, fn {relative, bytes, _executable?} -> {relative, bytes} end) ++
        Enum.flat_map(imported, fn {name, bundle} ->
          refuse_seed_owned_bundle_paths!(name, bundle.dir)
          entries_of(name, bundle)
        end) ++ product_guidance_entries()

    executables =
      Enum.flat_map(retained_files, fn
        {relative, _bytes, true} -> [relative]
        {_relative, _bytes, false} -> []
      end) ++
        Enum.flat_map(imported, fn {name, bundle} ->
          name
          |> bundle_sentinel_commands!(bundle.dir)
          |> Enum.map(&Path.join(["kungfu", name, &1]))
        end)

    case optional_ref_oid(dir, @product_incoming) do
      nil ->
        :ok

      pending ->
        if product_snapshot_metadata_if_present(dir, pending) && ancestor?(dir, pending, "main") do
          raise ArgumentError, "identity has an unpublished product relearn candidate"
        else
          git!(dir, ["update-ref", "-d", "refs/heads/#{@product_incoming}", pending])
        end
    end

    incoming_paths = Enum.map(entries, &elem(&1, 0))

    unknown_paths =
      if(is_nil(product_base.oid),
        do: product_base.unknown_paths ++ incoming_paths,
        else: product_base.unknown_paths
      )
      |> Enum.uniq()

    product_paths =
      (product_base.product_paths ++ incoming_paths ++ @seed_owned_paths)
      |> Enum.uniq()
      |> Enum.sort()

    metadata = %{
      "version" => 1,
      "base_oid" => product_base.oid,
      "base_source" => product_base.source,
      "previous_upstream" => upstream_prior,
      "previous_baseline" => product_base.previous_baseline,
      "expected_live" => expected_live,
      "org_revision" => git_output!(dir, ["rev-parse", "main"]),
      "handoff_policy" => handoff_policy,
      "unknown_paths" => unknown_paths,
      "product_paths" => product_paths,
      "provenance_conflicts" => [],
      "kungfu_sources" => Map.new(github, &recorded_import/1)
    }

    try do
      if product_base.oid do
        git!(dir, ["switch", "-C", @product_incoming, product_base.oid])
      else
        git!(dir, ["switch", "--orphan", @product_incoming])
      end

      replace_with_entries!(dir, entries)
      Enum.each(executables, &File.chmod!(Path.join(dir, &1), 0o755))
      git!(dir, ["add", "-A"])
      incoming_tree = git_output!(dir, ["write-tree"])

      metadata =
        Map.put(
          metadata,
          "provenance_conflicts",
          provenance_conflict_details(
            dir,
            if(handoff_policy, do: unknown_paths -- [@handoff_seed_path], else: unknown_paths),
            "main",
            incoming_tree,
            product_base
          )
        )

      encoded_metadata =
        metadata
        |> :erlang.term_to_binary([:deterministic])
        |> Base.url_encode64(padding: false)

      product_commit_message =
        message <> "\n\n" <> @product_metadata_trailer <> ": " <> encoded_metadata

      # The metadata names every product file, which can outgrow one argument.
      message_file = Path.join([dir, ".git", "TIGHTBEAM_PRODUCT_MESSAGE"])
      File.write!(message_file, product_commit_message)
      git!(dir, ["commit", "--allow-empty", "-F", message_file], "tightbeam")
      observe_identity_cleanup(File.rm(message_file), "remove product commit message")
      incoming = git_output!(dir, ["rev-parse", @product_incoming])
      git!(dir, ["switch", "main"])
      incoming
    rescue
      error ->
        if git_output!(dir, ["branch", "--show-current"]) == @product_incoming do
          # Main was clean, so everything here is the unfinished import.
          git!(dir, ["add", "-A"])
          git!(dir, ["switch", "--discard-changes", "main"])
        end

        if optional_ref_oid(dir, @product_incoming),
          do: git!(dir, ["update-ref", "-d", "refs/heads/#{@product_incoming}"])

        reraise error, __STACKTRACE__
    end
  end

  # What a later `relearn --resolve` needs to write a GitHub bundle's receipt.
  defp recorded_import({name, %{kept: reason, source: source}}),
    do: {name, %{"kept" => reason, "source" => source_to_strings(source)}}

  defp recorded_import({name, bundle}) do
    receipt = bundle_receipt(name, bundle)
    {name, %{"paths" => receipt.paths, "source" => source_to_strings(receipt.source)}}
  end

  defp source_to_strings(source),
    do: Map.new(source, fn {key, value} -> {Atom.to_string(key), value} end)

  defp source_from_strings(source) do
    %{
      repo: Map.fetch!(source, "repo"),
      path: source["path"],
      ref: source["ref"],
      commit: source["commit"]
    }
  end

  # A learned bundle that this build no longer ships, or a GitHub bundle this
  # import did not fetch, keeps the bytes it was last imported with: its receipt paths as they stand on the upstream branch. The
  # organization keeps the bundle until it unlearns it, and local edits on main
  # stay local edits.
  defp retained_bundle_files(_dir, _name, nil), do: []

  defp retained_bundle_files(dir, name, prior_product) do
    paths = read_receipt!(dir, "main", name).paths
    retained_upstream_files(dir, prior_product, paths)
  end

  defp retained_upstream_files(_dir, _prior_product, []), do: []

  defp retained_upstream_files(dir, prior_product, paths) do
    modes =
      dir
      |> git_output_bytes!(["ls-tree", "-r", "-z", prior_product, "--" | paths])
      |> String.split(<<0>>, trim: true)
      |> Map.new(fn line ->
        [meta, path] = String.split(line, "\t", parts: 2)
        [mode | _] = String.split(meta, " ")
        {path, mode}
      end)

    paths
    |> Enum.filter(&Map.has_key?(modes, &1))
    |> Enum.map(fn path ->
      {path, git_show_bytes!(dir, prior_product, path), Map.fetch!(modes, path) == "100755"}
    end)
  end

  defp provenance_conflict_details(dir, unknown_paths, org_revision, incoming_tree, product_base) do
    Enum.flat_map(unknown_paths, fn path ->
      org_entry = tree_entry(dir, org_revision, path)
      incoming_entry = tree_entry(dir, incoming_tree, path)
      base_entry = if product_base.oid, do: tree_entry(dir, product_base.oid, path)

      if org_entry == incoming_entry or
           (is_nil(org_entry) and proven_new_product_path_absence?(dir, org_revision, path)) do
        []
      else
        [
          %{
            "path" => path,
            "base_source" =>
              if(is_nil(base_entry),
                do: "historical-base-unavailable",
                else: product_base.source
              ),
            "base" => describe_tree_entry(base_entry),
            "org" => describe_tree_entry(org_entry),
            "incoming" => describe_tree_entry(incoming_entry)
          }
        ]
      end
    end)
  end

  defp missing_handoff_policy(dir) do
    paths =
      Path.wildcard(Path.join(dir, "rules/*.toml")) ++
        Path.wildcard(Path.join(dir, "kungfu/*/rules/*.toml"))

    policies =
      for path <- paths,
          {:ok, %{"reaction" => reactions}} <- [Toml.decode(File.read!(path))],
          %{"name" => "assignment-terminal-handoff"} = reaction <- List.wrap(reactions) do
        case Provenance.owner_for_path(dir, Path.relative_to(path, dir)) do
          {:kungfu, _} -> "restore-scoped-default"
          :substrate -> if organization_handoff?(reaction), do: "keep-organization-default"
        end
      end

    Enum.find(["keep-organization-default", "restore-scoped-default"], &(&1 in policies))
  end

  defp organization_handoff?(%{"name" => "assignment-terminal-handoff"} = declaration) do
    declaration |> Plan.compile!(nil) |> Plan.handoff_default?()
  rescue
    ArgumentError -> false
  end

  defp organization_handoff?(_declaration), do: false

  defp proven_new_product_path_absence?(dir, org_revision, path) do
    # A missing current entry alone can be a committed org deletion. Accept it as
    # fresh only when the identity has its neutral seed root and no path history.
    path in @product_path_overrides and
      neutral_seed_root(dir, org_revision) != nil and
      not path_in_history?(dir, org_revision, path)
  end

  defp neutral_seed_root(dir, revision) do
    roots =
      dir
      |> git_output!(["rev-list", "--max-parents=0", revision])
      |> String.split("\n", trim: true)

    case roots do
      [root] ->
        if git_output!(dir, ["show", "-s", "--format=%s", root]) == "seed: neutral-identity",
          do: root

      _ ->
        nil
    end
  end

  defp path_in_history?(dir, revision, path) do
    case System.cmd(
           "git",
           ["log", "--full-history", "--format=%H", revision, "--", ":(literal)#{path}"],
           cd: dir,
           stderr_to_stdout: true
         ) do
      {commits, 0} ->
        String.trim(commits) != ""

      {output, status} ->
        raise "git log for #{path} failed (#{status}): #{output}"
    end
  end

  defp merge_upstream(dir, message, author, expected_prior, before_commit) do
    incoming = git_output!(dir, ["rev-parse", @product_incoming])
    metadata = product_snapshot_metadata!(dir, incoming)

    try do
      merge_args = ["merge", "--no-ff", "--no-commit"]

      merge_args =
        if is_nil(metadata["base_oid"]),
          do: merge_args ++ ["--allow-unrelated-histories"],
          else: merge_args

      merge_args = merge_args ++ [@product_incoming, "-m", message]

      case System.cmd("git", without_auto_maintenance(merge_args),
             cd: dir,
             stderr_to_stdout: true,
             env: git_env(author)
           ) do
        {output, status} ->
          if status != 0 and conflict_paths(dir) == [] do
            cleanup_product_merge!(dir, incoming)
            {:error, String.trim(output)}
          else
            force_provenance_conflicts!(dir, metadata)
            restore_learned_paths!(dir, message)

            # Keep the exact shipped seed in the product snapshot. An existing
            # org-wide equivalent suppresses only its installation on org main.
            apply_handoff_policy!(dir, metadata["handoff_policy"])

            case conflict_paths(dir) do
              paths when paths != [] ->
                {:conflict, paths}

              [] ->
                case run_pre_merge_hook(dir, author) do
                  {_hook_output, 0} ->
                    case run_before_commit(before_commit, dir, incoming, expected_prior) do
                      {:ok, fingerprint} ->
                        git!(dir, ["commit", "-m", message], author)
                        {:ok, candidate_result(dir, expected_prior, fingerprint)}

                      {:error, reason} ->
                        cleanup_product_merge!(dir, incoming)
                        {:error, reason}
                    end

                  {hook_output, _hook_status} ->
                    cleanup_product_merge!(dir, incoming)
                    {:error, String.trim(hook_output)}
                end
            end
          end
      end
    rescue
      error ->
        if merge_pending?(dir) do
          cleanup_product_merge!(dir, incoming)
        else
          delete_product_incoming!(dir, incoming)
        end

        reraise error, __STACKTRACE__
    end
  end

  defp apply_handoff_policy!(dir, "keep-organization-default"),
    do: git!(dir, ["rm", "-f", "--ignore-unmatch", "--", @handoff_seed_path])

  defp apply_handoff_policy!(dir, "restore-scoped-default") do
    if path_exists_at?(dir, "MERGE_HEAD", @handoff_seed_path),
      do: git!(dir, ["checkout", "MERGE_HEAD", "--", @handoff_seed_path])
  end

  defp apply_handoff_policy!(_dir, nil), do: :ok

  defp run_before_commit(callback, dir, incoming, expected_prior) do
    case callback.() do
      :ok ->
        try do
          # Aborting the merge restores only what the index holds, so stage the
          # receipts first: a refused candidate then leaves nothing behind.
          git!(dir, ["add", "-A"])
          {:ok, validate_candidate_tree!(dir, expected_prior)}
        rescue
          error ->
            cleanup_product_merge!(dir, incoming)
            reraise error, __STACKTRACE__
        end

      {:error, reason} ->
        {:error, reason}

      other ->
        {:error, "pre-commit identity callback returned #{inspect(other)}"}
    end
  rescue
    error ->
      cleanup_product_merge!(dir, incoming)
      reraise error, __STACKTRACE__
  end

  defp force_provenance_conflicts!(dir, metadata) do
    metadata
    |> Map.get("provenance_conflicts", [])
    |> Enum.each(fn conflict ->
      path = Map.fetch!(conflict, "path")
      org_entry = tree_entry(dir, "main", path)
      incoming_entry = tree_entry(dir, "MERGE_HEAD", path)

      git!(dir, ["update-index", "--force-remove", "--", path])

      stages =
        [{2, org_entry}, {3, incoming_entry}]
        |> Enum.flat_map(fn
          {_stage, nil} -> []
          {stage, entry} -> [index_info_line(entry, stage, path)]
        end)

      if stages != [],
        do: git_input!(dir, ["update-index", "-z", "--index-info"], IO.iodata_to_binary(stages))

      # Keep the conflicted worktree at the organization's side. In
      # particular, an absent organization path stays absent when the
      # incoming side adds it, so an unresolved legacy deletion is not
      # silently replaced before the conflict is settled.
      restore_tree_path!(dir, path, org_entry)
    end)
  end

  defp index_info_line({mode, oid}, stage, path),
    do: [mode, " ", oid, " ", Integer.to_string(stage), "\t", path, <<0>>]

  defp restore_tree_path!(dir, path, nil), do: File.rm_rf!(Path.join(dir, path))

  defp restore_tree_path!(dir, path, {mode, oid}) do
    destination = Path.join(dir, path)
    File.rm_rf!(destination)
    File.mkdir_p!(Path.dirname(destination))
    bytes = git_output_bytes!(dir, ["cat-file", "blob", oid])

    case mode do
      "120000" ->
        File.ln_s!(bytes, destination)

      "160000" ->
        :ok

      _ ->
        File.write!(destination, bytes)
        if mode == "100755", do: File.chmod!(destination, 0o755)
    end
  end

  defp cleanup_product_merge!(dir, incoming) do
    if merge_pending?(dir), do: git!(dir, ["merge", "--abort"])
    delete_product_incoming!(dir, incoming)
  end

  defp product_snapshot_metadata_if_present(dir, revision) do
    message = git_output!(dir, ["show", "-s", "--format=%B", revision])

    encoded =
      message
      |> String.split("\n")
      |> Enum.find_value(fn line ->
        case String.split(line, ": ", parts: 2) do
          [@product_metadata_trailer, value] -> value
          _ -> nil
        end
      end)

    case encoded do
      nil ->
        nil

      value ->
        metadata =
          case Base.url_decode64(value, padding: false) do
            {:ok, payload} ->
              try do
                :erlang.binary_to_term(payload, [:safe])
              rescue
                _ -> :invalid
              end

            _ ->
              :invalid
          end

        case metadata do
          %{"version" => 1} = metadata ->
            metadata

          _ ->
            raise ArgumentError,
                  "identity product snapshot #{revision} has invalid provenance metadata"
        end
    end
  end

  defp product_snapshot_metadata!(dir, revision) do
    product_snapshot_metadata_if_present(dir, revision) ||
      raise ArgumentError, "identity product snapshot #{revision} has no provenance metadata"
  end

  defp provenance_conflicts_at_merge(dir) do
    case pending_product_snapshot(dir) do
      nil -> []
      {_incoming, metadata} -> Map.get(metadata, "provenance_conflicts", [])
    end
  end

  defp pending_product_snapshot(dir) do
    if merge_pending?(dir) do
      incoming = git_output!(dir, ["rev-parse", "MERGE_HEAD"])

      if metadata = product_snapshot_metadata_if_present(dir, incoming),
        do: {incoming, metadata}
    end
  end

  defp product_dispositions(dir, incoming, metadata, candidate) do
    base = product_tree_entries(dir, metadata["base_oid"])
    org = product_tree_entries(dir, metadata["org_revision"])
    product = product_tree_entries(dir, incoming)
    {merged, conflicts} = product_merge_result(dir, candidate)
    unknown = MapSet.new(metadata["unknown_paths"])
    provenance_conflicts = MapSet.new(metadata["provenance_conflicts"], &Map.fetch!(&1, "path"))

    paths = Enum.sort(Enum.uniq(metadata["product_paths"] ++ Map.keys(conflicts)))

    for path <- paths,
        {prior, local, next, outcome, known_base} =
          {base[path], org[path], product[path], merged[path], not MapSet.member?(unknown, path)},
        (known_base and prior != next) or local != next or Map.has_key?(conflicts, path) do
      stages = conflicts[path]

      disposition =
        cond do
          stages && MapSet.member?(provenance_conflicts, path) ->
            "base-unavailable"

          stages ->
            "conflict"

          path == @handoff_seed_path and metadata["handoff_policy"] == "keep-organization-default" ->
            "kept-organization-default"

          outcome == local and outcome != next ->
            "kept-organization"

          outcome == next and outcome == local ->
            "matched-product"

          outcome == next and is_nil(next) ->
            "removed-product"

          outcome == next and is_nil(local) ->
            "added-product"

          outcome == next ->
            "updated-product"

          true ->
            "combined"
        end

      result = %{
        path: path,
        disposition: disposition,
        base_source: if(known_base, do: metadata["base_source"], else: "unavailable"),
        base_revision: if(known_base, do: metadata["base_oid"])
      }

      if stages do
        git = "git -C #{Support.shell_quote(Path.expand(dir))} --literal-pathspecs"

        Map.put(result, :resolution, %{
          reason:
            if(disposition == "base-unavailable", do: "unknown base", else: "merge conflict"),
          accept_product: conflict_choice(git, path, "theirs", "3" in stages),
          keep_organization: conflict_choice(git, path, "ours", "2" in stages)
        })
      else
        result
      end
    end
  end

  defp conflict_choice(git, path, side, true) do
    quoted = Support.shell_quote(path)

    "#{git} checkout --#{side} -- #{quoted} && #{git} add -- #{quoted}"
  end

  defp conflict_choice(git, path, _side, false),
    do: "#{git} rm -f -- #{Support.shell_quote(path)}"

  defp product_tree_entries(_dir, nil), do: %{}

  defp product_tree_entries(dir, revision) do
    dir
    |> git_output_bytes!(["ls-tree", "-r", "-z", revision])
    |> String.split(<<0>>, trim: true)
    |> Map.new(fn entry ->
      [header, path] = String.split(entry, "\t", parts: 2)
      [mode, _type, oid] = String.split(header, " ")
      {path, {mode, oid}}
    end)
  end

  defp product_merge_result(dir, nil) do
    dir
    |> git_output_bytes!(["ls-files", "--stage", "-z"])
    |> String.split(<<0>>, trim: true)
    |> Enum.reduce({%{}, %{}}, fn entry, {entries, conflicts} ->
      [header, path] = String.split(entry, "\t", parts: 2)

      case String.split(header, " ") do
        [mode, oid, "0"] -> {Map.put(entries, path, {mode, oid}), conflicts}
        [_mode, _oid, stage] -> {entries, Map.update(conflicts, path, [stage], &[stage | &1])}
      end
    end)
  end

  defp product_merge_result(dir, candidate),
    do: {product_tree_entries(dir, candidate), %{}}

  defp run_pre_merge_hook(dir, author) do
    hook = Path.join([dir, ".git", "hooks", "pre-merge-commit"])

    if File.regular?(hook) do
      System.cmd("git", ["hook", "run", "pre-merge-commit"],
        cd: dir,
        stderr_to_stdout: true,
        env: git_env(author)
      )
    else
      {"", 0}
    end
  end

  defp refuse_seed_owned_bundle_paths!(name, bundle) do
    case Enum.find(@seed_owned_paths, &File.exists?(Path.join(bundle, &1))) do
      nil -> :ok
      path -> raise ArgumentError, "kungfu bundle #{name} claims seed-owned path #{path}"
    end
  end

  defp learned_bundle_names(dir, revision \\ "main") do
    git_output!(dir, ["ls-tree", "-r", "-z", "--name-only", revision, "--", "kungfu"])
    |> String.split(<<0>>, trim: true)
    |> Enum.flat_map(fn path ->
      case String.split(path, "/") do
        ["kungfu", name, "installed.toml"] -> [name]
        _ -> []
      end
    end)
    |> Enum.sort()
  end

  defp receipt_path(name), do: Path.join(["kungfu", name, "installed.toml"])

  defp remove_empty_parent_dirs!(dir, paths) do
    paths
    |> Enum.flat_map(&parent_dirs/1)
    |> Enum.uniq()
    |> Enum.sort_by(&(length(Path.split(&1)) * -1))
    |> Enum.each(fn relative ->
      case File.rmdir(Path.join(dir, relative)) do
        :ok ->
          :ok

        {:error, reason} when reason in [:enoent, :eexist, :enotempty] ->
          :ok

        {:error, reason} ->
          raise File.Error, action: "remove directory", path: relative, reason: reason
      end
    end)
  end

  defp parent_dirs(relative) do
    if Path.type(relative) == :relative and ".." not in Path.split(relative) do
      parent_dirs(Path.dirname(relative), [])
    else
      []
    end
  end

  defp parent_dirs(relative, parents) when relative in [".", ".."], do: parents

  defp parent_dirs(relative, parents) do
    parent_dirs(Path.dirname(relative), [relative | parents])
  end

  defp receipt_at(dir, revision, name) do
    path = receipt_path(name)

    case System.cmd("git", ["show", "#{revision}:#{path}"], cd: dir, stderr_to_stdout: true) do
      {bytes, 0} -> {:ok, parse_receipt!(bytes, path)}
      {_output, _status} -> :error
    end
  end

  defp read_receipt!(dir, revision, name) do
    case receipt_at(dir, revision, name) do
      {:ok, receipt} -> receipt
      :error -> raise ArgumentError, "kungfu bundle #{name} is not learned"
    end
  end

  defp parse_receipt!(bytes, path) do
    receipt = Toml.decode!(bytes)

    %{
      name: Map.fetch!(receipt, "name"),
      paths: Map.fetch!(receipt, "paths"),
      source: receipt["source"] && source_from_strings(receipt["source"])
    }
  rescue
    error -> raise ArgumentError, "#{path}: #{Exception.message(error)}"
  end

  defp write_receipt!(dir, receipt) do
    path = Path.join(dir, receipt_path(receipt.name))
    File.mkdir_p!(Path.dirname(path))

    paths = Enum.map_join(receipt.paths, ",\n", &"  #{inspect(&1)}")

    File.write!(
      path,
      "name = #{inspect(receipt.name)}\npaths = [\n#{paths}\n]\n" <>
        receipt_source(receipt.source)
    )
  end

  defp receipt_source(nil), do: ""

  defp receipt_source(source) do
    lines =
      for key <- [:repo, :path, :ref, :commit],
          value = Map.fetch!(source, key),
          do: "#{key} = #{inspect(value)}\n"

    "\n[source]\n" <> Enum.join(lines)
  end

  # Unlearn removes files on main, while the product baseline still contains
  # their previous import. An explicit learn reclaims absent imported paths;
  # paths still present on main keep their ordinary three-way merge conflicts.
  # This also handles identities unlearned before this restoration existed.
  defp restore_learned_paths!(dir, "learn: " <> name) do
    receipt = imported_bundle_receipt(dir, name)
    main_paths = tree_paths(dir, "main")

    receipt.paths
    |> Enum.reject(fn path ->
      Enum.any?(main_paths, fn existing ->
        existing == path or String.starts_with?(existing, path <> "/") or
          String.starts_with?(path, existing <> "/")
      end)
    end)
    |> Enum.each(fn path ->
      git!(dir, ["checkout", "MERGE_HEAD", "--", ":(literal)" <> path])
    end)
  end

  defp restore_learned_paths!(_dir, _message), do: :ok

  defp validate_learned_paths(dir, receipt) do
    case Enum.reject(receipt.paths, &File.regular?(Path.join(dir, &1))) do
      [] ->
        :ok

      paths ->
        {:error,
         "cannot learn #{receipt.name}: merged identity is missing imported bundle paths: " <>
           Enum.join(paths, ", ")}
    end
  end

  defp refresh_receipts_for_merge!(dir, "learn: " <> name) do
    receipt = imported_bundle_receipt(dir, name)

    case validate_learned_paths(dir, receipt) do
      :ok -> write_receipt!(dir, current_bundle_receipt(dir, name))
      {:error, reason} -> raise ArgumentError, reason
    end
  end

  defp refresh_receipts_for_merge!(dir, "relearn: " <> _names),
    do: refresh_receipts!(dir, learned_bundle_names(dir))

  defp refresh_receipts_for_merge!(_dir, _subject), do: :ok

  defp refresh_receipts!(dir, names) do
    # A retained bundle's receipt stays as it is; there is no new import to compare.
    names
    |> Enum.filter(fn name ->
      case incoming_github_import(dir, name) do
        nil -> shipped_bundle?(dir, "main", name)
        incoming -> not Map.has_key?(incoming, "kept")
      end
    end)
    |> Enum.each(fn name ->
      write_receipt!(dir, current_bundle_receipt(dir, name))
    end)
  end

  defp incoming_github_import(dir, name) do
    dir
    |> product_snapshot_metadata_if_present("MERGE_HEAD")
    |> Kernel.||(%{})
    |> get_in(["kungfu_sources", name])
  end

  defp imported_bundle_receipt(dir, name) do
    case incoming_github_import(dir, name) do
      nil ->
        bundle_receipt(name, %{dir: bundle_dir(name), source: nil})

      incoming ->
        %{name: name, paths: incoming["paths"], source: source_from_strings(incoming["source"])}
    end
  end

  defp current_bundle_receipt(dir, name) do
    imported = imported_bundle_receipt(dir, name)

    previously_owned =
      case receipt_at(dir, "main", name) do
        {:ok, receipt} -> receipt.paths
        :error -> []
      end

    newly_installed =
      imported.paths
      |> Enum.reject(&(&1 in previously_owned))
      |> Enum.filter(&index_matches_revision?(dir, "MERGE_HEAD", &1))

    paths =
      (previously_owned ++ newly_installed)
      |> Enum.uniq()
      |> Enum.filter(&File.regular?(Path.join(dir, &1)))
      |> Enum.sort()

    %{imported | paths: paths}
  end

  defp index_matches_revision?(dir, revision, path) do
    case System.cmd("git", ["diff", "--cached", "--quiet", revision, "--", path], cd: dir) do
      {_output, 0} -> true
      {_output, 1} -> false
      {output, status} -> raise "git diff failed #{status}: #{output}"
    end
  end

  defp path_exists_at?(dir, revision, path) do
    case System.cmd("git", ["ls-tree", "-r", "-z", "--name-only", revision, "--", path],
           cd: dir,
           stderr_to_stdout: true
         ) do
      {output, 0} ->
        output |> String.split(<<0>>, trim: true) |> Enum.member?(path)

      {output, status} ->
        Logger.warning("git ls-tree failed (#{status}): #{String.trim(output)}")
        false
    end
  end

  defp maybe_mint_grandfather_receipt!(dir) do
    if grandfather_receipt_pending?(dir) do
      if merge_pending?(dir) or git_output!(dir, ["status", "--porcelain"]) != "" do
        Logger.warning(
          "agentic-engineering grandfather receipt mint deferred: identity main is dirty or a merge is pending; retrying next boot"
        )
      else
        receipt = grandfather_receipt(dir)
        write_receipt!(dir, receipt)
        git!(dir, ["add", "-A", "--", receipt_path(receipt.name)])
        git!(dir, ["commit", "-m", "learn-receipt: agentic-engineering"], "tightbeam")
        publish_live_unmarked!(dir)
      end
    end
  end

  defp grandfather_receipt_pending?(dir) do
    root =
      dir
      |> git_output!(["rev-list", "--max-parents=0", "--reverse", "main"])
      |> String.split("\n", trim: true)
      |> List.first()

    # The mint lists the shipped bundle's files. A build that no longer ships it
    # leaves those files in place as organization files instead.
    "agentic-engineering" in available_bundle_names() and root != nil and
      git_output!(dir, ["show", "-s", "--format=%s", root]) ==
        "learn: agentic-engineering" and
      receipt_at(dir, "main", "agentic-engineering") == :error and
      not history_has_subject?(dir, "unlearn: agentic-engineering")
  end

  defp grandfather_receipt(dir) do
    paths =
      bundle_dir("agentic-engineering")
      |> source_entries()
      |> Enum.flat_map(fn {relative, _bytes} ->
        cond do
          relative in @seed_owned_paths ->
            []

          relative in @bundle_doc_paths and path_exists_at?(dir, "main", relative) ->
            [relative]

          relative in @bundle_doc_paths ->
            installed = Path.join(["kungfu", "agentic-engineering", relative])
            if path_exists_at?(dir, "main", installed), do: [installed], else: []

          path_exists_at?(dir, "main", relative) ->
            [relative]

          true ->
            []
        end
      end)
      |> Enum.sort()

    %{name: "agentic-engineering", paths: paths, source: nil}
  end

  defp history_has_subject?(dir, subject) do
    dir
    |> git_output!(["log", "--format=%s", "main"])
    |> String.split("\n", trim: true)
    |> Enum.member?(subject)
  end

  defp merge_pending?(dir), do: File.exists?(Path.join([dir, ".git", "MERGE_HEAD"]))

  defp merge_subject(dir) do
    dir
    |> Path.join(".git/MERGE_MSG")
    |> File.read!()
    |> String.split("\n", parts: 2)
    |> hd()
  end

  defp revision_catalog!(dir, revision) do
    paths =
      git_output!(dir, [
        "ls-tree",
        "-r",
        "-z",
        "--name-only",
        revision,
        "--",
        "guidance"
      ])
      |> String.split(<<0>>, trim: true)
      |> Enum.filter(&String.ends_with?(&1, ".md"))

    paths
    |> Enum.map(&{&1, git_show_bytes!(dir, revision, &1)})
    |> Renderer.catalog!()
    |> Map.put_new("operating-manual.md", %{
      path: "substrate:priv/guidance/operating-manual.md",
      bytes: Archetypes.builtin_fragments()["operating-manual.md"]
    })
  end

  defp maybe_exclude_materialized_skills(cwd, relative_skills) do
    case repo_root(cwd) do
      {:ok, root} ->
        if same_directory?(cwd, root) do
          relative = Path.join(relative_skills, "#{@reserved_prefix}*")
          exclude = git_path!(cwd, "info/exclude")
          File.mkdir_p!(Path.dirname(exclude))
          append_line_once!(exclude, relative)
        end

      _ ->
        :ok
    end
  end

  defp same_directory?(left, right) do
    case {File.stat(left), File.stat(right)} do
      {{:ok, left_stat}, {:ok, right_stat}} ->
        left_stat.inode == right_stat.inode and
          left_stat.major_device == right_stat.major_device

      _ ->
        false
    end
  end

  defp repo_root(cwd) do
    case System.cmd("git", ["rev-parse", "--show-toplevel"], cd: cwd, stderr_to_stdout: true) do
      {root, 0} -> {:ok, root |> String.trim() |> Path.expand()}
      _ -> :not_repo
    end
  end

  defp git_path!(cwd, relative) do
    path = git_output!(cwd, ["rev-parse", "--git-path", relative])
    if Path.type(path) == :absolute, do: path, else: Path.expand(path, cwd)
  end

  defp append_line_once!(path, line) do
    existing =
      case File.read(path) do
        {:ok, bytes} -> bytes
        {:error, :enoent} -> ""
      end

    unless line in String.split(existing, "\n") do
      separator = if existing == "" or String.ends_with?(existing, "\n"), do: "", else: "\n"
      File.write!(path, existing <> separator <> line <> "\n")
    end
  end

  defp edit_path(dir, archetype, :guidance) do
    {manifest_path, _qualified_name} = archetype_manifest_at!(dir, @live, archetype)
    short_name = Path.basename(manifest_path, ".toml")
    Path.join([dir, "guidance", "#{short_name}.md"])
  end

  # The shared operating manual every archetype includes. An org copy here
  # overrides the shipped manual for every archetype, flat or kungfu-qualified.
  defp edit_path(dir, _archetype, :operating_manual),
    do: edit_path(dir, nil, {:guidance, "operating-manual"})

  defp edit_path(dir, _archetype, {:guidance, name}),
    do: Path.join([dir, "guidance", "#{name}.md"])

  defp edit_path(dir, archetype, :manifest) do
    {manifest_path, _qualified_name} = archetype_manifest_at!(dir, @live, archetype, true)
    Path.join(dir, manifest_path)
  end

  defp edit_path(dir, _archetype, {:skill, name, _remove?}) do
    validate_name!(name)
    Path.join([dir, "skills", name, "SKILL.md"])
  end

  defp apply_edit!(dir, path, {:skill, name, true}, nil) do
    electors = skill_electors(Path.dirname(Path.dirname(Path.dirname(path))), name)

    if electors != [] do
      raise ArgumentError,
            "skill #{name} is still elected by: #{Enum.join(electors, ", ")}; de-elect first"
    end

    File.rm_rf!(Path.dirname(path))
    remove_path_from_receipts!(dir, Path.relative_to(path, dir))
  end

  defp apply_edit!(_dir, path, _target, content) when is_binary(content) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
  end

  defp remove_path_from_receipts!(dir, removed_path) do
    Enum.each(learned_bundle_names(dir), fn name ->
      receipt = read_receipt!(dir, "main", name)

      if removed_path in receipt.paths do
        write_receipt!(dir, %{receipt | paths: List.delete(receipt.paths, removed_path)})
      end
    end)
  end

  defp validate_candidate_tree!(dir, expected_prior) do
    fingerprint = tree_fingerprint!(dir)

    try do
      validate_tree!(dir)
      fingerprint
    rescue
      error in Tightbeam.Identity.IncludeError ->
        reraise Tightbeam.Identity.IncludeError.with_candidate(
                  error,
                  fingerprint,
                  expected_prior
                ),
                __STACKTRACE__
    end
  end

  defp validate_tree!(dir) do
    refuse_reserved_substrate_skills!(dir)

    dir
    |> Path.join("kungfu/*/manifest.toml")
    |> Path.wildcard()
    |> Enum.flat_map(fn path ->
      manifest = bundle_manifest!(File.read!(path), path)
      manifest_events(manifest, Path.basename(Path.dirname(path)))
    end)
    |> unique_events!()

    entries =
      dir
      |> Path.join("guidance/**/*.md")
      |> Path.wildcard()
      |> Enum.sort()
      |> Enum.map(&{Path.relative_to(&1, dir), File.read!(&1)})

    catalog =
      entries
      |> Renderer.catalog!()
      |> Map.put_new("operating-manual.md", %{
        path: "substrate:priv/guidance/operating-manual.md",
        bytes: Archetypes.builtin_fragments()["operating-manual.md"]
      })

    Enum.each(@universal_roots, fn name ->
      entry = required_catalog_entry!(catalog, name, "candidate-tree")
      Renderer.render!(entry.bytes, entry.path, catalog, universal_root: name)
    end)

    skills =
      dir
      |> Path.join("skills/*/SKILL.md")
      |> Path.wildcard()
      |> Enum.map(&(&1 |> Path.dirname() |> Path.basename()))
      |> MapSet.new()
      |> MapSet.union(MapSet.new(Tightbeam.Homes.baseline_skill_names()))

    dir
    |> archetype_paths()
    |> Enum.each(fn path ->
      archetype = Archetypes.parse_manifest!(File.read!(path), Path.relative_to(path, dir))
      _ = Archetypes.guidance_render(archetype, catalog)
      missing = Enum.reject(archetype.skills, &MapSet.member?(skills, &1))

      if missing != [] do
        raise ArgumentError,
              "archetype #{archetype.name} elects unknown skills: #{Enum.join(missing, ", ")}"
      end
    end)

    :ok
  end

  defp validate_revision_dir!(dir, revision, references \\ :skip) do
    catalog = revision_catalog!(dir, revision)

    Enum.each(@universal_roots, fn name ->
      entry = required_catalog_entry!(catalog, name, revision)
      Renderer.render!(entry.bytes, entry.path, catalog, universal_root: name)
    end)

    dir
    |> git_output!(["ls-tree", "-r", "-z", "--name-only", revision, "--", "archetypes", "kungfu"])
    |> String.split(<<0>>, trim: true)
    |> Enum.filter(fn path ->
      String.ends_with?(path, ".toml") and archetype_identity_path?(path)
    end)
    |> Enum.each(fn path ->
      archetype = Archetypes.parse_manifest!(git_show!(dir, revision, path), path)
      _ = Archetypes.guidance_render(archetype, catalog)

      Enum.each(archetype.skills, fn skill ->
        unless skill in Tightbeam.Homes.baseline_skill_names() or
                 path_exists_at?(dir, revision, "skills/#{skill}/SKILL.md") do
          raise ArgumentError, "archetype #{archetype.name} elects unknown skill: #{skill}"
        end
      end)
    end)

    Enum.each(Tightbeam.Homes.baseline_skill_names(), fn name ->
      if path_exists_at?(dir, revision, "skills/#{name}/SKILL.md") do
        raise ArgumentError,
              "identity revision #{revision} contains reserved substrate skill #{name}"
      end
    end)

    case references do
      :skip ->
        :ok

      :warn ->
        dir |> revision_reference_entries!(revision) |> Tightbeam.RuleReferences.warn_entries!()

      {:compare, live} ->
        candidate = revision_reference_entries!(dir, revision)
        prior = revision_reference_entries!(dir, live)
        Tightbeam.RuleReferences.validate_publication!(candidate, prior)
    end
  end

  defp revision_reference_entries!(dir, revision) do
    with_exported_identity!(dir, System.tmp_dir!(), revision, fn snapshot, _revision ->
      Tightbeam.RuleReferences.tree_entries!(Path.join(snapshot, "identity"))
    end)
  end

  defp refuse_reserved_substrate_skills!(dir) do
    for name <- Tightbeam.Homes.baseline_skill_names() do
      path = Path.join([dir, "skills", name, "SKILL.md"])

      if File.regular?(path) do
        raise ArgumentError,
              "#{path}: rename or remove the org copy; substrate names are reserved"
      end
    end
  end

  defp skill_electors(dir, skill) do
    dir
    |> archetype_paths()
    |> Enum.flat_map(fn path ->
      archetype = Archetypes.parse_manifest!(File.read!(path), Path.relative_to(path, dir))
      owner = Tightbeam.Identity.Provenance.owner_for_path(dir, Path.relative_to(path, dir))
      name = Tightbeam.Identity.Provenance.qualify(owner, archetype.name)
      if skill in archetype.skills, do: [name], else: []
    end)
    |> Enum.sort()
  end

  defp archetype_paths(dir) do
    (Path.wildcard(Path.join(dir, "archetypes/*.toml")) ++
       Path.wildcard(Path.join(dir, "kungfu/*/archetypes/*.toml")))
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp archetype_identity_path?(path) do
    case Path.split(path) do
      ["archetypes", _file] -> true
      ["kungfu", _name, "archetypes", _file] -> true
      _ -> false
    end
  end

  defp archetype_manifest_at!(identity_dir, revision, requested_name, create_substrate? \\ false) do
    files =
      identity_dir
      |> git_output!([
        "ls-tree",
        "-r",
        "-z",
        "--name-only",
        revision,
        "--",
        "archetypes",
        "kungfu"
      ])
      |> String.split(<<0>>, trim: true)
      |> Enum.filter(&archetype_identity_path?/1)

    owners =
      Tightbeam.Identity.Provenance.owners_for_paths_at_revision(identity_dir, files, revision)

    candidates =
      Enum.zip_with(files, owners, fn path, owner ->
        short_name = Path.basename(path, ".toml")

        %{
          path: path,
          short_name: short_name,
          owner: owner,
          name: Tightbeam.Identity.Provenance.qualify(owner, short_name)
        }
      end)

    case Enum.find(candidates, &(&1.name == requested_name)) do
      %{path: path, name: name} ->
        {path, name}

      nil ->
        if is_binary(requested_name) and not String.contains?(requested_name, ".") do
          names =
            candidates
            |> Enum.filter(&(&1.short_name == requested_name))
            |> Enum.map(& &1.name)
            |> Enum.uniq()
            |> Enum.sort()

          case names do
            [] when create_substrate? ->
              {"archetypes/#{requested_name}.toml", requested_name}

            [] ->
              raise ArgumentError, "unknown archetype: #{requested_name}"

            names ->
              raise ArgumentError,
                    "plain archetype #{requested_name} is not a substrate archetype; use one of: #{Enum.join(names, ", ")}"
          end
        else
          raise ArgumentError, "unknown archetype: #{requested_name}"
        end
    end
  end

  defp previous_target(path) do
    case File.read(path) do
      {:ok, bytes} -> {:present, bytes}
      {:error, :enoent} -> :absent
    end
  end

  defp restore_target!(path, {:present, bytes}) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, bytes)
  end

  defp restore_target!(path, :absent) do
    observe_identity_cleanup(File.rm(path), "remove rollback file")

    observe_identity_cleanup(File.rmdir(Path.dirname(path)), "remove rollback directory", [
      :enoent,
      :enotempty,
      :eexist
    ])
  end

  defp observe_identity_cleanup(result, operation, expected \\ [:enoent])

  defp observe_identity_cleanup({:error, reason, _path} = result, operation, expected) do
    observe_identity_cleanup({:error, reason}, operation, expected)
    result
  end

  defp observe_identity_cleanup({:error, reason} = result, operation, expected) do
    unless reason in expected do
      Logger.warning("Identity cleanup could not #{operation} (#{reason})")
    end

    result
  end

  defp observe_identity_cleanup(result, _operation, _expected), do: result

  defp edit_message(archetype, :guidance), do: "identity: edit #{archetype} guidance"
  defp edit_message(archetype, :manifest), do: "identity: edit #{archetype} manifest"
  defp edit_message(_archetype, :operating_manual), do: "identity: edit shared operating manual"
  defp edit_message(_archetype, {:guidance, name}), do: "identity: edit shared guidance #{name}"

  defp edit_message(_archetype, {:skill, name, true}),
    do: "identity: remove skill #{name}"

  defp edit_message(_archetype, {:skill, name, false}),
    do: "identity: edit skill #{name}"

  defp require_clean_main!(dir) do
    branch = git_output!(dir, ["branch", "--show-current"])

    if branch != "main" do
      raise ArgumentError, "identity working branch must be main (found #{branch})"
    end

    case git_output!(dir, ["status", "--porcelain"]) do
      "" -> :ok
      _ -> raise ArgumentError, "identity working tree is dirty; commit or discard it first"
    end
  end

  defp require_conflict!(dir) do
    unless File.exists?(Path.join([dir, ".git", "MERGE_HEAD"])) do
      raise ArgumentError, "identity is not in a conflicted re-learn"
    end
  end

  defp conflict_paths(dir) do
    git_output!(dir, ["diff", "-z", "--name-only", "--diff-filter=U"])
    |> String.split(<<0>>, trim: true)
  end

  @doc "Revalidate an exact candidate commit and advance live from its expected prior OID."
  @spec publish_live!(String.t(), map()) :: {:ok, String.t()} | {:error, map()}
  def publish_live!(base_dir, candidate), do: publish_live!(base_dir, candidate, :enforce)

  @doc false
  def publish_rail_scope_migration!(base_dir, candidate),
    do: publish_live!(base_dir, candidate, :warn)

  defp publish_live!(base_dir, candidate, references) do
    dir = identity_dir(base_dir)
    revision = Map.fetch!(candidate, :candidate_revision)
    expected = Map.fetch!(candidate, :expected_prior)

    with_live_revision_lock_in_dir(dir, fn actual ->
      cond do
        actual == revision ->
          {:ok, revision}

        actual != expected ->
          {:error,
           %{
             code: "identity_publication_conflict",
             message: unpublished_message(actual),
             expected: expected,
             actual: actual
           }}

        true ->
          mode = if references == :warn, do: :warn, else: {:compare, actual}
          validate_revision_dir!(dir, revision, mode)

          case System.cmd("git", ["merge-base", "--is-ancestor", expected, revision], cd: dir) do
            {_output, 0} ->
              case product_snapshot_for_candidate(dir, revision) do
                nil ->
                  git!(dir, ["update-ref", "refs/heads/#{@live}", revision, expected])
                  {:ok, revision}

                {incoming, metadata} ->
                  if metadata["expected_live"] != expected do
                    {:error,
                     %{
                       code: "identity_publication_conflict",
                       expected: metadata["expected_live"],
                       actual: expected
                     }}
                  else
                    publish_product_snapshot!(dir, revision, expected, incoming, metadata)
                  end
              end

            _ ->
              {:error,
               %{
                 code: "identity_publication_non_fast_forward",
                 message: unpublished_message(actual),
                 expected: expected
               }}
          end
      end
    end)
  end

  defp publish_live_unmarked!(dir) do
    with_live_revision_lock_in_dir(dir, fn live ->
      main = git_output!(dir, ["rev-parse", "main"])
      validate_revision_dir!(dir, main, {:compare, live})

      case System.cmd("git", ["merge-base", "--is-ancestor", live, main], cd: dir) do
        {_output, 0} ->
          case product_snapshot_for_candidate(dir, main) do
            nil ->
              git!(dir, ["update-ref", "refs/heads/#{@live}", main, live])

            {incoming, metadata} ->
              case publish_product_snapshot!(dir, main, live, incoming, metadata) do
                {:ok, _revision} ->
                  :ok

                {:error, result} ->
                  raise "cannot publish pending identity product snapshot: #{inspect(result)}"
              end
          end

        _ ->
          raise ArgumentError, "tightbeam/live cannot fast-forward to main"
      end

      main
    end)
  end

  defp product_snapshot_for_candidate(dir, revision) do
    case optional_ref_oid(dir, @product_incoming) do
      nil ->
        nil

      incoming ->
        case product_snapshot_metadata_if_present(dir, incoming) do
          nil ->
            nil

          metadata ->
            if first_parent_contains_product_merge?(dir, revision, incoming),
              do: {incoming, metadata},
              else: nil
        end
    end
  end

  defp first_parent_contains_product_merge?(dir, revision, incoming) do
    dir
    |> git_output!(["rev-list", "--first-parent", "--merges", revision])
    |> String.split("\n", trim: true)
    |> Enum.any?(fn merge ->
      case String.split(git_output!(dir, ["rev-list", "--parents", "-n", "1", merge]), " ",
             trim: true
           ) do
        [_commit, _first_parent, ^incoming] -> true
        _ -> false
      end
    end)
  end

  defp publish_product_snapshot!(dir, revision, expected_live, incoming, metadata) do
    expected_upstream = metadata["previous_upstream"]
    expected_baseline = metadata["previous_baseline"]

    if metadata["expected_live"] != expected_live do
      raise ArgumentError,
            "identity product snapshot was prepared against a different live revision"
    end

    commands = [
      "start",
      "update refs/heads/#{@live} #{revision} #{expected_live}",
      "update refs/heads/#{@upstream} #{incoming} #{expected_upstream}",
      if(expected_baseline,
        do: "update refs/heads/#{@product_baseline} #{incoming} #{expected_baseline}",
        else: "create refs/heads/#{@product_baseline} #{incoming}"
      ),
      "delete refs/heads/#{@product_incoming} #{incoming}",
      "prepare",
      "commit",
      ""
    ]

    try do
      git_input!(dir, ["update-ref", "--stdin"], Enum.join(commands, "\n"))
      {:ok, revision}
    rescue
      error ->
        {:error,
         %{
           code: "identity_publication_conflict",
           expected: expected_live,
           actual: git_output!(dir, ["rev-parse", @live]),
           detail: Exception.message(error)
         }}
    end
  end

  defp candidate_result(dir, expected_prior, fingerprint) do
    %{
      candidate_revision: git_output!(dir, ["rev-parse", "main"]),
      expected_prior: expected_prior,
      tree_fingerprint: fingerprint
    }
  end

  defp tree_fingerprint!(dir) do
    dir
    |> candidate_tree_entries("")
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.reduce(:crypto.hash_init(:sha256), fn {path, bytes}, context ->
      :crypto.hash_update(context, [path, <<0>>, bytes])
    end)
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end

  defp candidate_tree_entries(root, relative) do
    root
    |> Path.join(relative)
    |> File.ls!()
    |> Enum.reject(&(&1 == ".git" and relative == ""))
    |> Enum.sort()
    |> Enum.flat_map(fn entry ->
      child_relative = if relative == "", do: entry, else: Path.join(relative, entry)
      child = Path.join(root, child_relative)

      if File.dir?(child) do
        candidate_tree_entries(root, child_relative)
      else
        [{child_relative, File.read!(child)}]
      end
    end)
  end

  defp validate_name!(name) do
    unless is_binary(name) and Regex.match?(~r/^[A-Za-z0-9][A-Za-z0-9_-]*$/, name) do
      raise ArgumentError, "invalid skill name: #{inspect(name)}"
    end
  end

  defp git_show!(dir, revision, path) do
    git_output!(dir, ["show", "#{revision}:#{path}"])
  rescue
    error ->
      raise ArgumentError,
            "identity revision #{revision} has no #{path}: #{Exception.message(error)}"
  end

  defp git_show_bytes!(dir, revision, path) do
    case git_show_bytes(dir, revision, path) do
      {:ok, output} -> output
      {:error, _status, reason} -> raise reason
    end
  end

  defp git_show_bytes(dir, revision, path) do
    case System.cmd("git", ["show", "#{revision}:#{path}"], cd: dir, stderr_to_stdout: true) do
      {output, 0} ->
        {:ok, output}

      {output, status} ->
        {:error, status, "git show #{revision}:#{path} failed (#{status}): #{output}"}
    end
  end

  defp git_output!(dir, args) do
    case System.cmd("git", args, cd: dir, stderr_to_stdout: true) do
      {output, 0} -> String.trim_trailing(output)
      {output, status} -> raise "git #{Enum.join(args, " ")} failed (#{status}): #{output}"
    end
  end

  defp git!(dir, args, author \\ nil) do
    case System.cmd("git", without_auto_maintenance(args),
           cd: dir,
           stderr_to_stdout: true,
           env: git_env(author)
         ) do
      {_output, 0} -> :ok
      {output, status} -> raise "git #{Enum.join(args, " ")} failed (#{status}): #{output}"
    end
  end

  # Git launches automatic maintenance after commits and merges. By default it
  # detaches, so a worker can keep writing into an initialization candidate
  # after we rename it, or into a temporary identity after its owner starts
  # removing it. Waiting for it instead would put an unbounded child on the
  # identity write path (and, for initialization, under its lock) after Git has
  # already committed. So identity writes start no maintenance at all; the
  # identity repository stays small and is not part of any caller's own Git
  # maintenance policy.
  @doc false
  def without_auto_maintenance(args) do
    ["-c", "maintenance.auto=false", "-c", "gc.auto=0" | args]
  end

  defp git_env(nil), do: []

  defp git_env(name) do
    local = String.replace(name, ~r/[^A-Za-z0-9_.+-]/, "-")

    [
      {"GIT_AUTHOR_NAME", name},
      {"GIT_AUTHOR_EMAIL", "#{local}@tightbeam.local"},
      {"GIT_COMMITTER_NAME", name},
      {"GIT_COMMITTER_EMAIL", "#{local}@tightbeam.local"}
    ]
  end

  defp sha256(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
end
