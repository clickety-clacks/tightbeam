defmodule Mix.Tasks.Tightbeam.Doctor do
  use Mix.Task

  require Logger

  alias Mix.Tasks.Tightbeam.Catalog.Diff
  alias Tightbeam.Model
  alias Tightbeam.ModelCatalog
  alias Tightbeam.Placement
  alias Tightbeam.TerminalCredentialFailure

  @shortdoc "Check inference-free Tightbeam bootstrap readiness"

  @impl Mix.Task
  def run(args) do
    {options, positional, invalid} =
      OptionParser.parse(args, strict: [base_dir: :string, json: :boolean], aliases: [])

    if positional != [] or invalid != [] do
      Mix.raise("usage: mix tightbeam.doctor [--base-dir DIR] [--json]")
    end

    base_dir = Tightbeam.BaseDir.resolve(options[:base_dir])
    terminal_incidents = TerminalCredentialFailure.readonly_views(base_dir)

    terminal_by_key =
      Map.new(terminal_incidents, fn incident ->
        {{incident.host, incident.harness}, incident}
      end)

    catalog = Diff.fetch_live(base_dir, terminal_incidents: terminal_by_key)

    probe_config = %{base_dir: base_dir, cwd: Application.get_env(:tightbeam, :cwd, File.cwd!())}

    installed =
      for module <- Tightbeam.Harness.all(),
          match?(
            {:ok, _},
            Placement.harness_binary_probe(module.id(), probe_config, boot?: true)
          ),
          do: module.id()

    defaults = boot_defaults(base_dir, installed)

    inputs = [
      base_dir: base_dir,
      default_model: defaults.default_model,
      default_harness: Tightbeam.Harness.module!(defaults.default_harness).wire_name(),
      advertised_url:
        System.get_env("TIGHTBEAM_ADVERTISED_URL") ||
          Application.get_env(:tightbeam, :advertised_url),
      hosts: org_hosts(base_dir),
      github_remote_url: github_remote_url(),
      local_host_name: Placement.local_host_name(),
      credential_state: &local_credential_state(base_dir, &1),
      terminal_incidents: terminal_incidents,
      cli_bin: Path.join(base_dir, "bin")
    ]

    {status, report} = evaluate(catalog, inputs)
    Mix.shell().info(format(report, if(options[:json], do: :json, else: :human)))

    if status != 0 do
      Mix.raise(
        "bootstrap_not_ready: one or more checks above did not pass. Read the " <>
          "fix-if-failed column for each FAIL row; rows that say they could not " <>
          "verify are not failures of the thing they name."
      )
    end
  end

  @doc false
  def evaluate(catalog, inputs) do
    base_dir = Keyword.fetch!(inputs, :base_dir)
    default_harness = inputs |> Keyword.fetch!(:default_harness) |> to_string()
    default_model = Keyword.get(inputs, :default_model)
    advertised_url = Keyword.get(inputs, :advertised_url)
    hosts = Keyword.fetch!(inputs, :hosts)
    local_host_name = Keyword.fetch!(inputs, :local_host_name)
    cli_bin = Keyword.get(inputs, :cli_bin, Path.join(base_dir, "bin"))

    binary_probe =
      Keyword.get(inputs, :harness_binary_probe, fn harness, bin ->
        Placement.harness_binary_probe(harness, %{
          base_dir: base_dir,
          cli_bin: bin,
          cwd: Application.get_env(:tightbeam, :cwd, File.cwd!())
        })
      end)

    credential_probe = Keyword.get(inputs, :credential_state, fn _provider -> :unknown end)
    terminal_incidents = Keyword.get(inputs, :terminal_incidents, [])
    suppressed = MapSet.new(terminal_incidents, &{&1.host, &1.harness})

    github_probe =
      Keyword.get(inputs, :github_probe, fn hostname, remote_url ->
        Tightbeam.GithubAuth.probe(base_dir, hostname, remote_url)
      end)

    github_remote_url = Keyword.get(inputs, :github_remote_url)

    github_gh_path =
      Keyword.get_lazy(inputs, :github_gh_path, fn -> System.find_executable("gh") end)

    probes =
      for module <- Tightbeam.Harness.all(),
          probe = binary_probe.(module.id(), cli_bin),
          not Tightbeam.Harness.not_installed?(module, probe),
          do: {module.wire_name(), probe}

    harnesses = Enum.map(probes, &elem(&1, 0))
    probes = Map.new(probes)

    credential_states =
      Map.new(harnesses, fn harness ->
        provider = Tightbeam.Harness.parse!(harness).credential_provider()

        state =
          if MapSet.member?(suppressed, {local_host_name, harness}),
            do: :terminal,
            else: credential_probe.(provider)

        {harness, state}
      end)

    harness_checks =
      Map.new(harnesses, fn harness ->
        {harness,
         [
           harness_binary_check(Map.fetch!(probes, harness), harness),
           harness_auth_check(
             catalog,
             harness,
             Map.fetch!(credential_states, harness),
             base_dir,
             local_host_name
           )
         ]}
      end)

    ready_harnesses =
      Enum.filter(harnesses, fn harness ->
        Enum.all?(Map.fetch!(harness_checks, harness), &(&1.ok or &1.unverifiable))
      end)

    harness_checks =
      Enum.flat_map(harnesses, fn harness ->
        Enum.map(Map.fetch!(harness_checks, harness), fn check ->
          cond do
            check.ok -> check
            check.unverifiable -> check
            ready_harnesses != [] -> %{check | level: :warn}
            harness != default_harness -> %{check | level: :warn}
            true -> check
          end
        end)
      end)

    {github_check, github_status} =
      github_check(github_remote_url, github_probe, local_host_name, github_gh_path)

    non_harness_checks =
      [
        default_model_check(
          catalog,
          default_harness,
          default_model,
          Map.fetch!(credential_states, default_harness),
          base_dir,
          local_host_name
        ),
        identity_check(base_dir),
        advertised_url_check(advertised_url),
        hosts_check(hosts, local_host_name),
        github_check
      ]
      |> Enum.reject(&is_nil/1)

    checks = [hd(non_harness_checks)] ++ harness_checks ++ tl(non_harness_checks)

    ready =
      ready_harnesses != [] and
        Enum.all?(non_harness_checks, &(&1.ok or &1.unverifiable))

    {if(ready, do: 0, else: 1),
     %{
       checks: checks,
       github: github_status,
       ready: ready,
       terminal_credentials: terminal_incidents
     }}
  end

  @doc false
  def format(report, :json), do: JSON.encode!(report)

  def format(report, :human) do
    rows =
      Enum.map(report.checks, fn check ->
        [check.name, check.level |> Atom.to_string() |> String.upcase(), check.detail, check.fix]
      end)

    headings = ["check", "status", "detail", "fix-if-failed"]
    widths = column_widths([headings | rows])
    divider = Enum.map_join(widths, "-+-", &String.duplicate("-", &1))

    table = [format_row(headings, widths), divider] ++ Enum.map(rows, &format_row(&1, widths))

    terminal =
      case Map.get(report, :terminal_credentials, []) do
        [] -> []
        incidents -> [""] ++ Enum.map(incidents, & &1.canonical_statement)
      end

    (table ++ terminal) |> Enum.join("\n")
  end

  defp default_model_check(catalog, harness, model, credential_state, base_dir, host) do
    fix =
      "Set TIGHTBEAM_DEFAULT_MODEL to a live model and TIGHTBEAM_DEFAULT_EFFORT to one of " <>
        "its effort levels; see mix tightbeam.catalog.diff."

    cond do
      is_nil(model) ->
        check("default_model", false, "default model is not set", fix)

      credential_state == :missing ->
        module = Tightbeam.Harness.parse!(harness)

        check(
          "default_model",
          false,
          "#{Model.describe(model)} cannot be verified because " <>
            missing_credential_message(
              module.credential_provider(),
              harness,
              host,
              base_dir
            ),
          onboard_command(module.credential_provider(), host)
        )

      true ->
        case catalog do
          {:ok, inventories} ->
            default_model_inventory_check(inventories, harness, model, fix)

          {:ok, inventories, degraded} ->
            default_model_inventory_check(inventories, harness, model, fix, degraded)

          {:error, degraded} ->
            check(
              "default_model",
              false,
              "catalog_unavailable: #{catalog_error(degraded)}",
              fix
            )
        end
    end
  end

  defp default_model_inventory_check(inventories, harness, model, fix, degraded \\ %{}) do
    # The ENTRY decides whether an effort is required: a model with tiers needs
    # one, a model without tiers must not carry one. `nil` is a legal selection
    # for an untiered model, and rejecting it out of hand failed a default that
    # the gateway and the catalog both accept.
    entry =
      Enum.find(Map.get(inventories, harness, []), &ModelCatalog.names_same_model?(&1, model))

    live? = not is_nil(entry) and ModelCatalog.offers_effort?(entry, model.effort)
    reason = Map.get(degraded, harness)

    cond do
      live? ->
        check("default_model", true, "#{Model.describe(model)} is live for #{harness}", "")

      # An inventory that is empty BECAUSE the credential server could not be
      # reached says nothing about the model. Concluding "not live" from it sent
      # the operator to change a default model that was fine. An inventory empty
      # for any other reason still fails.
      unverifiable_credential?(reason) ->
        unverifiable(
          "default_model",
          "not verified here: #{harness} credential status is unavailable, so " <>
            "#{Model.describe(model)} liveness is UNKNOWN",
          "Not a model verdict — do not repoint TIGHTBEAM_DEFAULT_MODEL on the " <>
            "strength of this row. Check the running gateway's catalog."
        )

      # The model IS offered here and only the level is wrong, so say which
      # levels it has rather than sending the operator to re-pick a model that
      # was never the problem.
      not is_nil(entry) ->
        check("default_model", false, effort_mismatch(model, entry, harness), fix)

      true ->
        check("default_model", false, "#{Model.describe(model)} is not live for #{harness}", fix)
    end
  end

  defp effort_mismatch(model, %{efforts: []}, harness) do
    "#{model.family} on #{harness} has no effort tiers, so TIGHTBEAM_DEFAULT_EFFORT " <>
      "must be unset (it names #{inspect(model.effort)})"
  end

  defp effort_mismatch(%{effort: nil} = model, entry, harness) do
    "#{model.family} on #{harness} offers #{Enum.join(entry.efforts, "|")} — " <>
      "set TIGHTBEAM_DEFAULT_EFFORT to one of them"
  end

  defp effort_mismatch(model, entry, harness) do
    "#{model.family} on #{harness} does not offer effort #{inspect(model.effort)}; " <>
      "it offers #{Enum.join(entry.efforts, "|")}"
  end

  defp harness_auth_check(_catalog, harness, :native_unverified, _base_dir, _host) do
    unverifiable(
      "harness_auth:#{harness}",
      "Native Antigravity sign-in is unverified.",
      "Check sign-in in the dedicated Antigravity profile."
    )
  end

  defp harness_auth_check(_catalog, harness, :missing, base_dir, host) do
    auth_check(harness, false, :missing, 0, base_dir, host)
  end

  defp harness_auth_check({:ok, inventories}, harness, _credential_state, base_dir, host) do
    harness_auth_inventory_check(inventories, %{}, harness, base_dir, host)
  end

  defp harness_auth_check(
         {:ok, inventories, degraded},
         harness,
         _credential_state,
         base_dir,
         host
       ) do
    harness_auth_inventory_check(inventories, degraded, harness, base_dir, host)
  end

  defp harness_auth_check({:error, degraded}, harness, _credential_state, base_dir, host) do
    reason = Map.get(degraded, harness, {:catalog_fetch_aborted, degraded})

    auth_check(harness, false, reason, 0, base_dir, host)
  end

  defp harness_auth_inventory_check(inventories, degraded, harness, base_dir, host) do
    entries = Map.get(inventories, harness, [])
    ok = entries != []

    reason = Map.get(degraded, harness, :empty_inventory)

    auth_check(harness, ok, reason, length(entries), base_dir, host)
  end

  defp auth_check(harness, ok, reason, live_refs, base_dir, host) do
    cond do
      ok ->
        check("harness_auth:#{harness}", true, "#{harness} fetched #{live_refs} live refs", "")

      unverifiable_credential?(reason) ->
        unverifiable(
          "harness_auth:#{harness}",
          auth_detail(harness, reason, base_dir, host),
          auth_fix(harness, reason, host)
        )

      true ->
        check(
          "harness_auth:#{harness}",
          false,
          auth_detail(harness, reason, base_dir, host),
          auth_fix(harness, reason, host)
        )
    end
  end

  # `credential_server_unavailable` is NOT a credential fault — it is this task
  # being unable to look. The Credentials server does not run inside a bare mix
  # task, so a healthy org and a never-onboarded one produce the same reason here.
  # Reporting `dead_sign_in` and "Re-onboard the credential" for it is false twice
  # over: it asserts a dead sign-in nobody observed, and it sends the operator to
  # re-onboard a credential that may be perfectly live. Say what happened instead.
  # Matched on the TERM, not on its inspect text. Both producers emit
  # `{:needs_onboarding, :credential_server_unavailable}` (gateway.ex,
  # model_catalog.ex) and the catalog wraps it as `{:unavailable, reason}`, so the
  # wrapper is peeled rather than pattern-matched at every depth. This decides an
  # EXIT CODE now, so a renamed atom must break the match loudly instead of
  # sliding past a substring test.
  defp unverifiable_credential?({:unavailable, reason}), do: unverifiable_credential?(reason)
  defp unverifiable_credential?({:credential_status_unavailable, _detail}), do: true
  defp unverifiable_credential?({:needs_onboarding, reason}), do: unverifiable_credential?(reason)
  defp unverifiable_credential?(:credential_server_unavailable), do: true
  defp unverifiable_credential?(_reason), do: false

  defp auth_detail(harness, reason, base_dir, host) do
    cond do
      missing_credential?(reason) ->
        module = Tightbeam.Harness.parse!(harness)

        missing_credential_message(module.credential_provider(), harness, host, base_dir)

      match?({:unavailable, {:credential_status_unavailable, _}}, reason) ->
        "not verified here: #{harness} credential status on #{host} is unavailable; " <>
          "no credential health was established"

      unverifiable_credential?(reason) ->
        "not verified here: the credential server does not run inside a bare mix " <>
          "task, so #{harness} credential state is UNKNOWN from this command"

      match?({:unavailable, {:terminal_credential_failure, _}}, reason) ->
        {:unavailable, {:terminal_credential_failure, incident_id}} = reason
        "terminal credential incident #{incident_id} suppresses #{harness} on #{host}"

      true ->
        "dead_sign_in: harness=#{harness} reason=#{inspect(reason)}"
    end
  end

  defp auth_fix(harness, reason, host) do
    cond do
      missing_credential?(reason) ->
        onboard_command(Tightbeam.Harness.parse!(harness).credential_provider(), host)

      match?({:unavailable, {:credential_status_unavailable, _}}, reason) ->
        "Retry the host check; do not re-onboard from this result."

      unverifiable_credential?(reason) ->
        "Not a credential verdict — do not re-onboard on the strength of this row. " <>
          "Read the running gateway's catalog for #{harness}, or run the checkout " <>
          "smoke preflight described in docs/SMOKE.md against this base_dir."

      match?({:unavailable, {:terminal_credential_failure, _}}, reason) ->
        "Follow the terminal credential capacity statement below."

      true ->
        "Re-onboard the #{harness} harness credential."
    end
  end

  defp missing_credential?({:unavailable, reason}), do: missing_credential?(reason)
  defp missing_credential?({:needs_onboarding, reason}), do: missing_credential?(reason)
  defp missing_credential?(:missing), do: true
  defp missing_credential?(_reason), do: false

  defp missing_credential_message(provider, harness, host, base_dir) do
    "Tightbeam has no credential for #{provider} on #{host}. It does not use or import " <>
      "your normal #{harness} CLI login; Tightbeam keeps its own credential under " <>
      "#{Path.join(base_dir, "auth")}. Run on #{host}: #{onboard_command(provider, host)}"
  end

  defp onboard_command(provider, _host),
    do: Tightbeam.Credentials.onboard_command(provider)

  # Doctor formats and reports; Tightbeam.GithubAuth judges. This check owns
  # only the presentation of the probe result — the readiness model lives in
  # one place, like local_credential_state asking Tightbeam.Credentials.
  defp github_check(nil, _github_probe, _host, _gh_path), do: {nil, nil}

  defp github_check(remote_url, github_probe, host, configured_gh_path) do
    case Tightbeam.GithubAuth.hostname(remote_url) do
      nil ->
        {nil, nil}

      hostname ->
        scrubbed_remote = Tightbeam.GithubAuth.scrub_detail(remote_url)

        repair =
          "tightbeam onboard github --hostname #{hostname} --remote #{scrubbed_remote}"

        case github_probe.(hostname, remote_url) do
          {:ok, status} ->
            account = Map.get(status, :account)
            protocol = Map.get(status, :git_protocol)
            gh_path = Map.get(status, :gh_path) || configured_gh_path
            storage = Map.get(status, :storage, "file")

            detail =
              "GitHub #{hostname} is live for #{account || "active account"}" <>
                if(protocol, do: " via #{protocol}", else: "") <>
                "; host #{host}; gh #{gh_path || "missing"}; state live; " <>
                "account #{account || "unknown"}; protocol #{protocol || "unknown"}; " <>
                "storage #{storage}"

            readiness = %{
              account: account,
              gh_path: gh_path,
              git_protocol: protocol,
              host: host,
              hostname: hostname,
              repair: nil,
              state: "live",
              storage: storage
            }

            {check("github_auth:#{hostname}", true, detail, ""), readiness}

          {:error, state, detail} ->
            state = to_string(state)
            gh_path = configured_gh_path
            storage = if state == "missing_cli", do: nil, else: "file"
            detail = Tightbeam.GithubAuth.scrub_detail(detail)

            readiness = %{
              account: nil,
              gh_path: gh_path,
              git_protocol: nil,
              host: host,
              hostname: hostname,
              repair: if(state == "rate_limited", do: nil, else: repair),
              state: state,
              storage: storage
            }

            remedy =
              if state == "rate_limited",
                do:
                  "Wait for the GitHub API rate limit to reset, then retry. " <>
                    "Signing in again will not help.",
                else: "Run on this host: #{repair}. Do not paste a PAT into an agent."

            {check(
               "github_auth:#{hostname}",
               false,
               "#{state}: #{detail}; host #{host}; hostname #{hostname}; " <>
                 "gh #{gh_path || "missing"}; state #{state}; account unknown; " <>
                 "protocol unknown; storage #{storage || "unknown"}",
               remedy
             ), readiness}
        end
    end
  end

  defp github_remote_url do
    case System.cmd("git", ["config", "--get", "remote.origin.url"], stderr_to_stdout: true) do
      {url, 0} ->
        url = String.trim(url)
        if url == "", do: nil, else: url

      _ ->
        nil
    end
  rescue
    error in ErlangError ->
      unless error.original == :enoent do
        Logger.warning(
          "Doctor git remote lookup failed to launch git (#{error_class(error.original)})"
        )
      end

      nil
  end

  defp error_class(reason) when is_atom(reason), do: reason
  defp error_class({tag, _detail}) when is_atom(tag), do: tag
  defp error_class(_reason), do: :unclassified

  @doc false
  def local_credential_state(_base_dir, :antigravity), do: :native_unverified

  def local_credential_state(base_dir, provider) do
    host = Placement.local_host_name()
    host_config = %{ssh: nil, base_dir: base_dir, cli_bin: nil}
    target = %{
      base_dir: base_dir,
      host_name: host,
      host_config: host_config,
      sh: fn [command | args] -> System.cmd(command, args, stderr_to_stdout: true) end
    }

    present? =
      Tightbeam.Credentials.kind_at(base_dir, provider) != :none and
        Tightbeam.Harness.all()
        |> Enum.filter(&(&1.credential_provider() == provider))
        |> Enum.reject(&Tightbeam.Harness.borrows_sign_ins?/1)
        |> Enum.any?(fn module ->
          home = Tightbeam.Credentials.resolved_home(%{}, target, module.id(), "shared")
          module.credential_ready?(target, home)
        end)

    if present?, do: :present, else: :missing
  end

  defp harness_binary_check({:ok, %{version: version}}, harness) do
    check("harness_binary:#{harness}", true, version, "")
  end

  defp harness_binary_check({:error, %{message: message}}, harness) do
    check(
      "harness_binary:#{harness}",
      false,
      message,
      "Correct the executable problem above, then re-run mix tightbeam.doctor."
    )
  end

  defp harness_binary_check({:error, reason}, harness) do
    check(
      "harness_binary:#{harness}",
      false,
      inspect(reason),
      "Install the #{harness} CLI and ensure it is on PATH."
    )
  end

  defp identity_check(base_dir) do
    identity_dir = Path.join(base_dir, "identity")

    populated =
      File.dir?(base_dir) and File.dir?(identity_dir) and
        File.dir?(Path.join(identity_dir, ".git")) and populated_identity(identity_dir)

    {populated?, detail} =
      case populated do
        true ->
          {true, "#{identity_dir} is a populated identity repo"}

        false ->
          {false, "#{base_dir} or its populated identity repo is missing"}

        {:error, reason} ->
          {false, "#{identity_dir} could not be listed: #{:file.format_error(reason)}"}
      end

    check("base_dir_identity", populated?, detail, "Run mix tightbeam.init.")
  end

  defp advertised_url_check(url) when is_binary(url) do
    ok = String.trim(url) != ""
    detail = if ok, do: url, else: "advertised URL is empty"
    check("advertised_url", ok, detail, "Set TIGHTBEAM_ADVERTISED_URL.")
  end

  defp advertised_url_check(_missing) do
    check(
      "advertised_url",
      false,
      "advertised URL is not set",
      "Set TIGHTBEAM_ADVERTISED_URL."
    )
  end

  # RULED: doctor never creates org state. The registry lives in the org DB now
  # (host-registry-v1), so it is opened READ-ONLY, and only when the file already
  # exists — an org that has not booted yet has no DB, which is a fact for the
  # table, not a failure of anything this task checks.
  @doc false
  def org_hosts(base_dir) do
    db_path = Path.join(base_dir, "state.db")

    if File.exists?(db_path) do
      {:ok, conn} = Exqlite.Sqlite3.open(db_path, mode: :readonly)

      try do
        {:ok, stmt} =
          Exqlite.Sqlite3.prepare(conn, "SELECT name, ssh, baseDir, cliBin FROM hosts")

        {:ok, rows} = Exqlite.Sqlite3.fetch_all(conn, stmt)
        :ok = Exqlite.Sqlite3.release(conn, stmt)

        rows
        |> Map.new(fn [name, ssh, host_base, cli_bin] ->
          {name, %{ssh: ssh, base_dir: host_base, cli_bin: cli_bin}}
        end)
        |> Map.put(Placement.local_host_name(), %{ssh: nil, base_dir: base_dir, cli_bin: nil})
      after
        case Exqlite.Sqlite3.close(conn) do
          :ok ->
            :ok

          {:error, reason} ->
            Logger.warning("Doctor org database close failed (#{error_class(reason)})")
        end
      end
    else
      :absent
    end
  end

  defp hosts_check(:absent, _local_host_name) do
    unverifiable(
      "hosts_registered",
      "org database absent — there is no host registry to read yet",
      "Not a registration verdict — the org DB is created when the gateway boots."
    )
  end

  defp hosts_check(hosts, local_host_name) do
    ok = Map.has_key?(hosts, local_host_name)

    detail =
      if ok,
        do: "local host #{local_host_name} resolves",
        else: "local host #{local_host_name} is not registered"

    check("hosts_registered", ok, detail, "Register a host.")
  end

  @doc false
  def boot_defaults(base_dir, installed) do
    # Standalone Mix tasks can run without runtime.exs having supplied these settings.
    harness =
      System.get_env("TIGHTBEAM_DEFAULT_HARNESS") ||
        Application.get_env(:tightbeam, :default_harness)

    model = Model.default_from_env() || Application.get_env(:tightbeam, :default_model)

    Tightbeam.Application.apply_installed_defaults(
      %{base_dir: base_dir, default_harness: nil, default_model: nil},
      installed,
      harness: harness,
      model: model,
      log?: false
    )
  end

  # An unlistable identity directory is not a missing one; keep the reason.
  defp populated_identity(identity_dir) do
    case File.ls(identity_dir) do
      {:ok, entries} ->
        File.regular?(Path.join([identity_dir, ".git", "HEAD"])) and
          Enum.any?(entries, &(&1 != ".git"))

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp check(name, ok, detail, fix) do
    level = if(ok, do: :pass, else: :fail)

    %{
      name: name,
      ok: ok,
      unverifiable: false,
      level: level,
      detail: detail,
      fix: if(ok, do: "", else: fix)
    }
  end

  # A check that could not be PERFORMED is not a check that FAILED. It stays in
  # the table — the operator must still see the gap — but it cannot decide the
  # exit status. Before this, `mix tightbeam.doctor` exited non-zero against a
  # fully healthy org, so any deploy script gating on it was broken by a limit of
  # the diagnostic rather than by anything wrong with the installation.
  defp unverifiable(name, detail, fix) do
    %{name: name, ok: false, unverifiable: true, level: :info, detail: detail, fix: fix}
  end

  defp catalog_error(degraded) do
    degraded
    |> Enum.sort()
    |> Enum.map_join(", ", fn {harness, reason} -> "#{harness}=#{inspect(reason)}" end)
  end

  defp column_widths(rows) do
    rows
    |> Enum.zip()
    |> Enum.map(fn column ->
      column |> Tuple.to_list() |> Enum.map(&String.length/1) |> Enum.max()
    end)
  end

  defp format_row(values, widths) do
    values
    |> Enum.zip(widths)
    |> Enum.map_join(" | ", fn {value, width} -> String.pad_trailing(value, width) end)
  end
end
