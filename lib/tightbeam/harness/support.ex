defmodule Tightbeam.Harness.Support do
  @moduledoc false

  alias Tightbeam.ErrorDiagnostic

  @ssh_opts ["-o", "BatchMode=yes", "-o", "ConnectTimeout=5"]
  # The production-identity vars (exact names) are folded in so a DB env overlay
  # cannot re-inject the poison R3 scrubs (RELEASE_*, instance selectors, ERTS
  # paths). Their prefixes (e.g. RELEASE_*) are enforced in
  # placement.ex `unreserved_env_name/1`, which a flat list cannot express.
  @reserved_overlay_env_vars ~w(PATH CLAUDE_CONFIG_DIR CODEX_HOME GH_CONFIG_DIR TIGHTBEAM_URL PI_CODING_AGENT_DIR PI_ACP_PI_COMMAND) ++
                               Tightbeam.ProductionIdentityEnv.exact()
  @bundle_path Path.expand("bundle.json", __DIR__)
  @external_resource @bundle_path
  @credential_live_timeout_ms @bundle_path
                              |> File.read!()
                              |> JSON.decode!()
                              |> get_in([
                                "vector_contract",
                                "credential_live?",
                                "default_timeout_ms"
                              ])

  def ssh_opts, do: @ssh_opts

  @doc false
  def reserved_overlay_env_vars, do: @reserved_overlay_env_vars

  def local?(target), do: target.host_config.ssh == nil

  @doc false
  def adapter_patch_detail(detail, label, :applied),
    do: detail <> "; #{label} adapter patch applied"

  def adapter_patch_detail(detail, label, :already_present),
    do: detail <> "; #{label} adapter patch already present"

  def adapter_patch_detail(detail, label, :unsupported_version),
    do: detail <> "; #{label} adapter patch skipped (unsupported version)"

  def adapter_patch_detail(detail, _label, _result), do: detail

  def system_cmd([command | args]), do: System.cmd(command, args, stderr_to_stdout: true)

  # For probes whose STDOUT is the answer: ssh chatters on stderr even when it
  # succeeds, and a warning spliced into a JSON body is a malformed catalog. The
  # SCRIPT's own stderr is merged inside the script (`exec 2>&1`), so a failure
  # still carries its reason; only ssh's is kept out.
  # Match Conn's shell lookup/escaping and inherited process cwd, carrying
  # local environment overlays in process options without dumping their values.
  def system_cmd_out({:harness_launch_probe, command, env}) do
    shell_cmd = Enum.map_join(command, " ", &shell_quote/1)

    # Drop shell/Node/SSH diagnostics before exec. Capture even shell startup
    # errors at the port boundary so they cannot reach gateway stderr; an
    # unusable captured readback simply leaves the launch unattributed.
    System.cmd(System.find_executable("sh"), ["-c", "exec 2>/dev/null\nexec " <> shell_cmd],
      env: env,
      stderr_to_stdout: true
    )
  end

  def system_cmd_out([command | args]), do: System.cmd(command, args)

  # Generous enough for a slow model-list response, bounded because a probe runs
  # inside the catalog's refresh task: an unbounded one leaves the entry
  # `refreshing: true` forever, which is a liveness hole, not a slow answer.
  @catalog_probe_timeout_s 30

  @doc false
  def catalog_probe_timeout_s, do: @catalog_probe_timeout_s

  @doc """
  The home of the sign-in a sign-in context names, as launches resolve it: the
  login home of a sign-in made through Tightbeam, else its slot's home.
  """
  @spec sign_in_home(map(), atom()) :: String.t()
  def sign_in_home(%{sign_in: %{"slot" => slot}} = context, harness) do
    config = Map.get(context.options, :account_writer_config) || %{}
    Tightbeam.Credentials.resolved_home(config, sign_in_target(context), harness, slot)
  end

  @doc """
  The credential file a model-list check reads: the added account's when the
  check names one, else the shared login's.
  """
  @spec catalog_credential_path(map(), module()) :: String.t()
  def catalog_credential_path(%{sign_in: %{}} = state, module) do
    state
    |> sign_in_home(module.id())
    |> Tightbeam.Credentials.credential_path(module.credential_provider())
  end

  def catalog_credential_path(state, module) do
    Tightbeam.Credentials.credential_path(
      state.base_dir,
      Map.get(state, :host_name, Tightbeam.Placement.local_host_name()),
      module.credential_provider()
    )
  end

  @doc "The harness target on the host a sign-in context names."
  @spec sign_in_target(map()) :: map()
  def sign_in_target(context) do
    %{
      host_name: context.host_name,
      host_config: context.host_config,
      base_dir: context.base_dir,
      sh: Map.get(context.options, :sh, &system_cmd_out/1)
    }
  end

  @doc """
  The modification time, in wall-clock milliseconds, of the regular file at
  `path` on the host a sign-in context names, or `:missing`. Reads metadata
  only, never the file. Adapters use it to tell when their harness last
  rewrote its sign-in file.
  """
  @spec file_modified_at(map(), String.t()) :: {:ok, integer()} | :missing
  def file_modified_at(%{host_config: %{ssh: ssh}} = context, path) when is_binary(ssh) do
    sh = Map.get(context.options, :sh, &system_cmd_out/1)
    quoted = shell_quote(path)

    script =
      "test -f #{quoted} && test ! -L #{quoted} && " <>
        "{ stat -c %Y #{quoted} 2>/dev/null || stat -f %m #{quoted}; }"

    with {output, 0} <- sh.(catalog_probe_argv(ssh, script)),
         {seconds, ""} <- Integer.parse(String.trim(output)) do
      {:ok, seconds * 1000}
    else
      _ -> :missing
    end
  end

  def file_modified_at(_context, path) do
    case File.lstat(path, time: :posix) do
      {:ok, %File.Stat{type: :regular, mtime: seconds}} -> {:ok, seconds * 1000}
      _ -> :missing
    end
  end

  @doc """
  Renew through `renew` and report whether the sign-in file at `path` moved
  forward: the harness rewrites it on every renewal it makes. `renew` answers
  `{:refused, reason}` when the harness is known not to have renewed, whatever
  it did to the file.
  """
  @spec renewal_by_file(
          map(),
          String.t(),
          (-> :ok | {:error, term()} | {:refused, term()})
        ) ::
          :renewed | {:not_renewed, term()}
  def renewal_by_file(context, path, renew),
    do: renewal_by_saved_at(fn -> file_modified_at(context, path) end, renew)

  @doc """
  `renewal_by_file/3` for a harness that may save its sign-in somewhere other
  than a file. `saved_at` says when the sign-in was last saved, or `:missing`.
  """
  @spec renewal_by_saved_at(
          (-> {:ok, integer()} | :missing),
          (-> :ok | {:error, term()} | {:refused, term()})
        ) ::
          :renewed | {:not_renewed, term()}
  def renewal_by_saved_at(saved_at, renew) do
    before = saved_at.()
    result = renew.()

    case {result, before, saved_at.()} do
      {{:refused, reason}, _before, _after} -> {:not_renewed, {:error, reason}}
      {_result, {:ok, was}, {:ok, now}} when now > was -> :renewed
      {_result, :missing, {:ok, _now}} -> :renewed
      _ -> {:not_renewed, result}
    end
  end

  @doc """
  When a sign-in file last rewritten at its modification time is next due for
  renewal, `renew_after_ms` later; a missing file has nothing to renew.
  """
  @spec renewal_due_by_file(map(), String.t(), pos_integer()) ::
          {:due_at, integer()} | {:no_renewal, String.t()}
  def renewal_due_by_file(context, path, renew_after_ms),
    do: renewal_due_by_saved_at(file_modified_at(context, path), path, renew_after_ms)

  @doc """
  `renewal_due_by_file/3` for a sign-in last saved at `saved_at`, which may be
  somewhere other than the file at `path`.
  """
  @spec renewal_due_by_saved_at({:ok, integer()} | :missing, String.t(), pos_integer()) ::
          {:due_at, integer()} | {:no_renewal, String.t()}
  def renewal_due_by_saved_at(saved_at, path, renew_after_ms) do
    case saved_at do
      {:ok, saved_at} -> {:due_at, saved_at + renew_after_ms}
      :missing -> {:no_renewal, "no sign-in file at #{path}"}
    end
  end

  @doc """
  The argv for a catalog probe on `dest` (nil = this machine).

  A catalog is derived on the host that owns the credential, and for codex it
  also needs a fact only that host's binary can state, so the probe is a script
  either way — the only difference is whether ssh carries it. Non-login `sh -c`
  on purpose: a login shell's profile banner would land in the middle of the
  JSON body, and SATELLITE.md already requires the harness CLIs to be on a PATH
  a non-login ssh shell can see.
  """
  @spec catalog_probe_argv(String.t() | nil, String.t()) :: [String.t()]
  def catalog_probe_argv(nil, script), do: ["sh", "-c", script]

  def catalog_probe_argv(dest, script),
    do: ["ssh" | @ssh_opts] ++ [dest, "sh", "-c", shell_quote(script)]

  @doc """
  The PATH assignment that gives a command run on a host the toolchain its
  adapters receive, or "" when the gateway configuration is unavailable.
  """
  def toolchain_path_prefix(%{base_dir: _} = config, host) do
    path = Tightbeam.Placement.toolchain_path_preview(config, host)
    prefix = String.trim_trailing(path, ":$PATH")
    suffix = if prefix == path, do: "", else: ~s(:"$PATH")
    "PATH=" <> shell_quote(prefix) <> suffix <> " "
  end

  def toolchain_path_prefix(_config, _host), do: ""

  @doc """
  Run one account command on a login's host, bounded, returning
  `{:ok, {stdout, status}}` or `{:error, reason}`.
  """
  def run_account_command(target, script, opts \\ []) do
    run = opts[:sh_out] || Map.get(target, :sh_out) || Map.get(target, :sh) || (&system_cmd_out/1)
    bounded_run(run, catalog_probe_argv(target.host_config.ssh, script), 5_000)
  end

  @doc "The host's `tightbeam` executable for account helpers."
  def account_helper(target) do
    Path.join(target.host_config[:cli_bin] || target[:cli_bin] || "", "tightbeam")
  end

  @doc false
  def catalog_probe_argv(nil, script, %{sh: sh}), do: [sh, "-c", script]

  def catalog_probe_argv(dest, script, %{ssh: ssh, sh: sh}),
    do: [ssh | @ssh_opts] ++ [dest, sh, "-c", shell_quote(script)]

  @doc """
  The curl line every catalog probe ends in.

  `-f` is deliberately absent: on 400 or 401 both vendors return a JSON body
  that names the actual problem — an outdated `client_version`, a grant that
  needs signing in again — and that sentence is the one the operator needs.
  curl has no way to hand back a status except to print it, so it rides in on a
  trailing line, followed by whatever else the probe learned ON the host.
  """
  @spec catalog_curl(String.t(), [String.t()], String.t()) :: String.t()
  def catalog_curl(url, headers, trailer \\ "") do
    catalog_curl(url, headers, trailer, "curl")
  end

  @doc false
  def catalog_curl(url, headers, trailer, curl) do
    header_args = Enum.map_join(headers, " ", &~s(-H "#{&1}"))

    ~s(#{shell_quote(curl)} -sS --max-time #{@catalog_probe_timeout_s} ) <>
      ~s(-w "\\n%{http_code}#{trailer}" ) <> header_args <> " " <> ~s("#{url}")
  end

  @doc """
  Run a catalog probe and split the body from its trailing status line.

  Returns the fields after the status untouched, for whatever the probe was
  asked to report back about the host it ran on.
  """
  @spec catalog_probe(fun(), [String.t()]) ::
          {:ok, String.t(), [String.t()]} | {:error, term()}
  def catalog_probe(sh, argv), do: catalog_probe(sh, argv, nil)

  @doc false
  @spec catalog_probe(fun(), [String.t()], String.t() | nil) ::
          {:ok, String.t(), [String.t()]} | {:error, term()}
  def catalog_probe(sh, argv, host) do
    case sh.(argv) do
      {output, 0} ->
        {body, last_line} = split_trailing_line(output)

        case String.split(last_line, " ", trim: true) do
          [status | trailer] ->
            case Integer.parse(status) do
              {code, ""} when code in 200..299 -> {:ok, body, trailer}
              {code, ""} -> {:error, {:http_status, code, String.trim(body)}}
              _ -> {:error, {:probe_unrecognized, String.trim(output)}}
            end

          [] ->
            {:error, {:probe_unrecognized, String.trim(output)}}
        end

      {output, exit} ->
        case satellite_command_version_mismatch(output, host, "catalog-probe") do
          nil -> {:error, {:probe_failed, exit, String.trim(output)}}
          mismatch -> {:error, mismatch}
        end
    end
  end

  @doc false
  @spec satellite_command_version_mismatch(String.t(), String.t() | nil, String.t()) ::
          {:satellite_command_version_mismatch, String.t(), String.t()} | nil
  def satellite_command_version_mismatch(output, host, command)
      when is_binary(output) and is_binary(host) and is_binary(command) do
    lowered = String.downcase(output)

    if String.contains?(lowered, "unknown command") or
         String.contains?(lowered, "no such command") or
         String.contains?(lowered, "unrecognized command") or
         String.match?(output, ~r/(?:\A|\n)usage:\s*tightbeam(?:\s|\z)/i) do
      {:satellite_command_version_mismatch, host, command}
    end
  end

  def satellite_command_version_mismatch(_output, _host, _command), do: nil

  defp split_trailing_line(output) do
    case output |> String.trim_trailing("\n") |> String.split("\n") |> Enum.split(-1) do
      {body, [last]} -> {Enum.join(body, "\n"), last}
      _ -> {output, ""}
    end
  end

  @doc false
  def owned_home_entries(rails_file, extra \\ []) do
    [
      ".tightbeam/manifest",
      rails_file
      | Enum.map(Tightbeam.Homes.baseline_skill_names(), &"skills/#{&1}") ++ extra
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.sort()
  end

  def credential_transport(target, %{command: command} = request) do
    with {:ok, invocation} <- credential_transport_argv(target, command) do
      case target.sh.(invocation) do
        {output, 0} ->
          decode_credential_transport(request, output)

        {output, exit} ->
          {:error, {:transport_exit, exit, String.trim(output)}}
      end
    end
  end

  defp credential_transport_argv(target, command) do
    if local?(target) do
      {:ok, command}
    else
      case absolute_executable(target, "ssh") do
        {:ok, ssh} ->
          {:ok,
           [ssh | ssh_opts()] ++
             [
               target.host_config.ssh,
               "/bin/sh",
               "-lc",
               shell_quote(Enum.map_join(command, " ", &shell_quote/1))
             ]}

        {:error, name} ->
          {:error, {:executable_not_found, name}}
      end
    end
  end

  def absolute_executable(container, name) do
    find =
      Map.get(container, :find_executable) ||
        get_in(container, [:options, :find_executable]) ||
        (&System.find_executable/1)

    case find.(name) do
      path when is_binary(path) ->
        if Path.type(path) == :absolute, do: {:ok, path}, else: {:error, name}

      _ ->
        {:error, name}
    end
  end

  defp decode_credential_transport(%{response: :catalog}, output) do
    {body, trailer} = split_trailing_line(output)

    case Integer.parse(String.trim(trailer)) do
      {status, ""} -> {:ok, %{status: status, headers: %{}, body: body}}
      _ -> {:error, {:malformed_transport_response, :missing_http_status}}
    end
  end

  defp decode_credential_transport(%{response: :credential_recheck}, output) do
    case JSON.decode(output) do
      {:ok, %{"verification" => "expired", "refreshable" => true}} ->
        {:ok, %{verification: :credential_expired, refreshable: true}}

      {:ok, %{"verification" => "expiry_unknown", "refreshable" => true}} ->
        {:ok, %{verification: :credential_expiry_unknown, refreshable: true}}

      {:ok, %{"verification" => "expired"}} ->
        {:ok, %{verification: :credential_expired}}

      {:ok, %{"verification" => "expiry_unknown"}} ->
        {:ok, %{verification: :credential_expiry_unknown}}

      _ ->
        decode_credential_transport(%{}, output)
    end
  end

  defp decode_credential_transport(_request, output) do
    case JSON.decode(output) do
      {:ok, decoded} ->
        {:ok,
         %{
           status: decoded["status"],
           headers: decoded["headers"],
           body: decoded["body"]
         }}

      {:error, reason} ->
        {:error, {:malformed_transport_response, reason}}
    end
  end

  def credential_live_result(target, request, opts) do
    transport = Keyword.fetch!(opts, :transport)
    timeout_ms = Keyword.get(opts, :timeout_ms, @credential_live_timeout_ms)

    case bounded_call(fn -> transport.(target, request) end, timeout_ms) do
      {:ok, {:ok, %{verification: reason, refreshable: true}}} ->
        {:unknown, {reason, :refresh_token_present}}

      {:ok, {:ok, %{verification: reason}}} ->
        {:unknown, reason}

      {:ok, {:ok, %{status: status}}} when status in 200..299 ->
        :live

      {:ok, {:ok, %{status: status}}} when status in [401, 403] ->
        {:dead, {:http_status, status}}

      {:ok, {:ok, %{status: status}}} ->
        {:unknown, {:http_status, status}}

      {:ok, {:error, reason}} ->
        {:unknown, reason}

      :timeout ->
        {:unknown, :timeout}
    end
  end

  def run!(target, command) do
    case target.sh.(command) do
      {_output, 0} -> :ok
      {_output, exit} -> raise "command failed with exit #{exit}: #{Enum.join(command, " ")}"
    end
  end

  def shell_quote(script), do: "'" <> String.replace(script, "'", "'\\''") <> "'"

  def bounded_probe(binary, target) do
    run = Map.get(target, :run, &system_cmd/1)
    timeout = Map.get(target, :timeout, 2_000)

    with bin when is_binary(bin) <- binary,
         {:ok, {output, 0}} when is_binary(output) <-
           bounded_run(run, [bin, "--version"], timeout) do
      {:ok, %{bin: bin, version: String.trim(output)}}
    else
      nil ->
        {:error, :not_found}

      # The Harness contract types this detail as text that operators read, so the
      # exit status and the redacted output both stay in it.
      {:ok, {output, status}} when is_binary(output) and is_integer(status) ->
        output = output |> String.trim() |> ErrorDiagnostic.redact_text()
        {:error, {:exec_failed, "exit=#{status} output=#{inspect(output)}"}}

      {:ok, {:error, reason}} ->
        {:error, {:exec_failed, run_failure_text(reason)}}

      {:error, reason} ->
        {:error, {:exec_failed, run_failure_text(reason)}}
    end
  end

  defp run_failure_text({:timeout, ms}), do: "timed out after #{ms}ms"

  defp run_failure_text({:transport_exception, message}) when is_binary(message),
    do: "raised: #{ErrorDiagnostic.redact_text(message)}"

  defp run_failure_text(reason), do: JSON.encode!(ErrorDiagnostic.encode_term(reason))

  @account_contract "account_shared_entries/account_sign_in/account_complete_sign_in/account_credential_entries"
  @credential_contract "credential_hollow_reason/banked_credential/onboarded_metadata/recheck_credential/confirm_terminal_auth/credential_auth_dir"
  @renewal_contract "sign_in_renewal_due/renew_sign_in"

  @doc "A harness's sandbox needs, with an empty list for each kind it leaves out."
  @spec sandbox_needs(keyword()) :: Tightbeam.Harness.sandbox_needs()
  def sandbox_needs(needs) do
    Map.merge(
      %{domains: [], read: [], write: [], protect: [], executables: [], env: [], switches: []},
      Map.new(needs)
    )
  end

  @doc """
  Write the file `name` in `directory` by a rename, so a link already at its name
  is replaced and never followed. It is made beside the directory, not in it: an
  agent whose directory it is sees only the finished file. A directory on another
  disk gets a copy first, because a rename cannot cross disks. `cp` sets the mode
  on the file it has open, so it follows no link put at the copy's name.
  """
  @spec replace_file!(String.t(), String.t(), iodata(), non_neg_integer()) :: :ok
  def replace_file!(directory, name, content, mode) do
    staged = "#{directory}.#{System.unique_integer([:positive])}.new"
    path = Path.join(directory, name)
    File.rm_rf!(staged)

    try do
      File.write!(staged, content, [:exclusive])
      File.chmod!(staged, mode)

      case File.rename(staged, path) do
        :ok -> :ok
        {:error, :exdev} -> replace_from_other_disk!(staged, path)
        {:error, _reason} -> File.rename!(staged, path)
      end
    after
      File.rm(staged)
    end
  end

  defp replace_from_other_disk!(staged, path) do
    random = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    copy = Path.join(Path.dirname(path), ".tightbeam-#{random}.new")

    try do
      {_output, 0} = System.cmd("cp", ["-p", staged, copy], stderr_to_stdout: true)
      File.rename!(copy, path)
    after
      File.rm(copy)
    end
  end

  @doc "A private sandbox home that starts with these entries of the account's home."
  @spec sandbox_home(String.t(), keyword()) :: map()
  def sandbox_home(account_home, contents) do
    from = &Path.join(account_home, &1)

    %{
      sign_in:
        for(
          {name, renews} <- Keyword.get(contents, :sign_in, []),
          do: {name, from.(name), renews}
        ),
      copy: for(name <- Keyword.get(contents, :copy, []), do: {name, from.(name)}),
      keep: Keyword.get(contents, :keep, [])
    }
  end

  @doc false
  def conformance_vectors(module, profile) do
    %{
      "prepare_launch" => prepare_launch_vectors(module, profile),
      "ensure_adapter" => ensure_adapter_vectors(module, profile),
      "session_config" => session_config_vectors(module, profile),
      "owned_home_entries" => owned_home_entries_vectors(profile),
      "reconcile_home" => reconcile_home_vectors(module, profile),
      "materialize_skills" => materialize_skills_vectors(module, profile),
      "credential_ready?" => credential_vectors(module, profile),
      "credential_live?" => credential_live_vectors(module, profile),
      "install_cli_projection" => install_cli_projection_vectors(module),
      "probe_cli" => probe_cli_vectors(module, profile),
      "classify_auth_event" => classification_vectors(module, profile.auth_events, :auth),
      "classify_subagent_event" =>
        classification_vectors(module, profile.subagent_events, :subagent),
      "failure_evidence" => failure_evidence_vectors(profile),
      "conversation_missing?" => conversation_missing_vectors(profile),
      "fetch_catalog" => catalog_vectors(module, profile),
      "capacity_usage" => capacity_vectors(profile),
      "wire_projection" => wire_projection_vectors(module, profile),
      @account_contract => account_vectors(profile),
      @credential_contract => [
        vector("banked_credential", :credential_lifecycle_holds, %{}, :supported)
      ],
      @renewal_contract => [vector("no_sign_in", :sign_in_renewal_holds, %{}, :supported)],
      "sandbox_needs/sandbox_home" => [vector("declared", :sandbox_needs_hold, %{}, :supported)]
    }
  end

  @doc false
  def observe_vector(module, "prepare_launch", %{input: input}),
    do: observe_launch(module, input.profile, input.locality, input.rails, input.kind)

  def observe_vector(module, "ensure_adapter", %{input: input}),
    do: observe_adapter(module, input.profile, input.locality, input.presence)

  def observe_vector(module, "session_config", %{input: input}),
    do: module.session_config(%{}, input.guidance).meta

  def observe_vector(module, "owned_home_entries", %{input: input}) do
    write_set = observe_reconcile_home(module, input.profile).write_set

    if module.owned_home_entries() == write_set,
      do: :matches_reconcile_write_set,
      else: {:mismatch, %{owned_entries: module.owned_home_entries(), write_set: write_set}}
  end

  def observe_vector(module, "reconcile_home", %{input: input}),
    do: observe_reconcile_home(module, input.profile)

  def observe_vector(module, "materialize_skills", %{input: input}),
    do: observe_materialize_skills(module, input.profile)

  def observe_vector(module, "credential_ready?", %{input: input}),
    do: observe_credential(module, input.profile, input.case)

  def observe_vector(module, "credential_live?", %{input: input}),
    do: observe_credential_live(module, input.profile, input.case)

  def observe_vector(module, "install_cli_projection", %{input: input}),
    do: observe_cli_projection(module, input.case, input.effect)

  def observe_vector(module, "probe_cli", %{input: input}),
    do: observe_probe_cli(module, input.profile)

  def observe_vector(module, "classify_auth_event", %{input: input}),
    do: module.classify_auth_event(input.envelope)

  def observe_vector(module, "classify_subagent_event", %{input: input}),
    do: module.classify_subagent_event(input.envelope)

  def observe_vector(module, "failure_evidence", %{input: input}) do
    evidence =
      module.failure_evidence(input.reason, %{
        origin: :turn,
        stage: "prompt",
        model: nil,
        observed_at: 0
      })

    if evidence[:class] == "rate-limit-dead" and
         (evidence[:account_quota?] == true or evidence[:authoritative?] == true),
       do: :account_out,
       else: :not_account_out
  end

  def observe_vector(module, "conversation_missing?", %{input: input}),
    do: module.conversation_missing?(input.reason)

  def observe_vector(module, "fetch_catalog", %{input: input}),
    do: observe_catalog(module, input.profile, input.case)

  def observe_vector(module, "capacity_usage", %{input: input}),
    do: observe_capacity(module, input.profile)

  def observe_vector(module, @account_contract, %{input: %{}}), do: observe_account(module)

  def observe_vector(module, @credential_contract, %{input: %{}}),
    do: observe_credential_lifecycle(module)

  def observe_vector(module, @renewal_contract, %{input: %{}}),
    do: observe_sign_in_renewal(module)

  def observe_vector(module, "sandbox_needs/sandbox_home", %{input: %{}}),
    do: observe_sandbox_needs(module)

  def observe_vector(module, "wire_projection", %{input: %{}}) do
    {:ok, decoded} = module.wire_projection() |> JSON.decode()
    Map.take(decoded, ~w(id wire_name install_package cli_binary process_markers))
  end

  # Eight cases, not four: a harness's launch plan is a function of locality,
  # rails AND the host's credential kind. For claude the kind decides which
  # environment variable carries the credential; for codex it decides nothing,
  # because codex reads its own auth.json — and running codex under both kinds
  # PINS that invariance instead of assuming it.
  defp prepare_launch_vectors(_module, profile) do
    profile =
      if profile.wire_name == "codex" do
        config = codex_inventory_fixture()

        %{
          profile
          | rails_env: {"CODEX_CONFIG", config},
            remote_rails_env: "CODEX_CONFIG=#{shell_quote(config)}"
        }
      else
        profile
      end

    for locality <- [:local, :remote],
        rails <- [:railed, :lawless],
        kind <- [:subscription, :api_key] do
      case_name = "#{locality}_#{rails}_#{kind}"

      vector(
        case_name,
        expected_launch(profile, locality, rails, kind),
        %{profile: profile, locality: locality, rails: rails, kind: kind}
      )
    end
  end

  defp observe_launch(module, profile, locality, rails, kind) do
    with_tmp("launch", fn base ->
      home = Path.join(base, "home")
      local? = locality == :local
      adapter = adapter_path(base, profile.adapter_bin, locality)
      if profile.wire_name == "pi", do: install_fake_adapter!(adapter, profile)
      token_path = Path.join(home, profile.credential_file)
      File.mkdir_p!(Path.dirname(token_path))
      File.write!(token_path, "vector-token\n")

      target = %{
        base_dir: base,
        host_name: "vector",
        host_config: %{base_dir: base, ssh: if(local?, do: nil, else: "vector@remote")},
        adapter_binary: adapter,
        sh: launch_probe_shell(profile),
        find_executable: fn
          "cursor-agent" -> Path.join([base, "2026.12.29-c9d2c23", "cursor-agent"])
          executable -> System.find_executable(executable)
        end,
        realpath: fn path -> {:ok, path} end,
        sha256: &cursor_vector_sha256/1,
        verify_adapter_shim: fn _shim, _launcher -> :ok end
      }

      target =
        if Map.has_key?(profile, :launch_catalog) do
          Map.put(target, :credential_status, fn :opencode_go, _host -> :onboarded end)
        else
          target
        end

      opts = [
        common_env: [{"COMMON", "1"}],
        remote_env: ["REMOTE=1"],
        lineage: "tb-vector",
        # The projected map is unconditional. The railed/lawless axis is org
        # law; Codex also gates without law to witness its identity hook.
        rails: %{"hooks" => %{"PreToolUse" => []}},
        statutes: rails == :railed,
        credential_kind: kind,
        cursor_api_key_loader: fn _ -> {:ok, "vector-token"} end,
        cursor_rails_sha256: String.duplicate("a", 64),
        ensure_workdir: fn _host, _cwd, _content, _opts -> :ok end,
        sh_out: launch_probe_shell(profile)
      ]

      with {:ok, checked} <- Tightbeam.Harness.preflight_launch(module, target, home, opts),
           {:ok, plan} <- Tightbeam.Harness.prepare_launch(module, target, home, checked) do
        plan
      end
      |> launch_observation()
      |> normalize_paths(base, home)
    end)
  end

  defp launch_probe_shell(%{launch_catalog: %{url: url, body: body}} = profile) do
    fn command ->
      script = Enum.join(command, " ")

      cond do
        String.contains?(script, url) ->
          {body <> "\n200", 0}

        String.contains?(script, "cat ") ->
          {JSON.encode!(%{"version" => profile.adapter_version}), 0}

        true ->
          {"", 0}
      end
    end
  end

  defp launch_probe_shell(%{wire_name: "codex"}) do
    fn command ->
      if "node" in command and "-e" in command,
        do: {codex_inventory_fixture(), 0},
        else: {"", 0}
    end
  end

  # What the host prints for a harness that configures itself there.
  defp launch_probe_shell(%{launch_answer: answer}), do: fn _command -> {answer <> "\n", 0} end

  defp launch_probe_shell(_profile), do: fn _command -> {"", 0} end

  defp codex_inventory_fixture do
    JSON.encode!(%{
      "bypass_hook_trust" => true,
      "skills" => %{"config" => [%{"path" => "/personal/skill/SKILL.md", "enabled" => false}]}
    })
  end

  defp expected_launch(%{native_disabled: true}, _locality, _rails, _kind),
    do: disabled_native_refusal()

  defp expected_launch(profile, locality, rails, kind) do
    if kind in Map.get(profile, :unsupported_launch_kinds, []) do
      {:error, %{code: "DIV-CURSOR-API-KEY-ONLY", message: "Cursor requires a banked API key"}}
    else
      expected_supported_launch(profile, locality, rails, kind)
    end
  end

  defp expected_supported_launch(profile, locality, rails, kind) do
    base = "<BASE>"
    home = "<HOME>"
    adapter = adapter_path(base, profile.adapter_bin, locality)
    local? = locality == :local
    railed? = rails == :railed

    plan =
      if profile.wire_name == "cursor" do
        if local? do
          [
            cmd: [Path.join(base, profile.pinned_cli_path), "acp"],
            env: [
              {"CURSOR_CONFIG_DIR", home},
              {"AGENT_CLI_CREDENTIAL_STORE", "memory"},
              {"CURSOR_API_KEY", "vector-token"},
              {"COMMON", "1"}
            ]
          ]
        else
          {:error,
           %{
             code: "DIV-CURSOR-LOCAL-ONLY",
             message:
               "Cursor shim harness is gateway-local only until remote zero-listener probe exists"
           }}
        end
      else
        expected_standard_launch(profile, locality, kind, base, home, adapter)
      end

    plan =
      if profile.railed_probe and (railed? or Map.get(profile, :always_probe, false)) do
        Keyword.merge(plan,
          probe_cwd: Path.join(base, "work/gate-probe"),
          probe_model:
            Map.get(
              profile,
              :probe_model,
              Tightbeam.Model.new("gpt-5.6-sol", effort: "medium")
            )
        )
      else
        plan
      end

    launch_observation(plan)
  end

  defp expected_standard_launch(profile, locality, kind, base, home, adapter) do
    # Most harnesses launch a bare adapter; one that takes arguments supplies
    # `launch_argv: fn base, home -> [argument] end`.
    argv =
      case Map.get(profile, :launch_argv) do
        nil -> [adapter]
        builder when locality == :local -> builder.(base, home)
        builder -> base |> builder.(home) |> Enum.map(&shell_quote/1)
      end

    if locality == :local do
      extra =
        Map.fetch!(profile.local_extra_env, kind) ++
          if(profile.rails_env, do: [profile.rails_env], else: [])

      # Most harnesses deliver their projected home through ONE env var (`home_env`). A harness
      # whose home projection needs several (OpenCode: XDG_DATA_HOME/XDG_CONFIG_HOME plus the
      # out-of-tree OPENCODE_CONFIG gate) supplies `local_home_env: fn base, home -> [{k, v}] end`.
      home_entries =
        case Map.get(profile, :local_home_env) do
          nil -> [{profile.home_env, home}]
          builder when is_function(builder, 2) -> builder.(base, home)
        end

      [
        cmd: argv,
        env: home_entries ++ [{"COMMON", "1"} | extra]
      ]
    else
      ssh = if profile.wire_name == "pi", do: System.find_executable("ssh"), else: "ssh"
      env = if profile.wire_name == "pi", do: "/usr/bin/env", else: "env"

      remote_env =
        profile.remote_prefix.(base, home, kind) ++
          ["REMOTE=1"] ++
          if(profile.remote_rails_env,
            do: [profile.remote_rails_env],
            else: []
          )

      [
        cmd:
          [ssh | ssh_opts()] ++
            ["vector@remote", "exec", env | remote_env] ++ argv,
        env: [{"TIGHTBEAM_LINEAGE", "tb-vector"}]
      ]
    end
  end

  defp launch_observation({:error, _refusal} = error), do: error

  defp launch_observation(plan) do
    argv = Keyword.fetch!(plan, :cmd)

    %{
      argv: argv,
      env: Keyword.fetch!(plan, :env),
      serialized_command: Enum.map_join(argv, " ", &shell_quote/1),
      probe_cwd: Keyword.get(plan, :probe_cwd),
      probe_model: Keyword.get(plan, :probe_model)
    }
  end

  # A harness that runs a program from the host's PATH installs nothing.
  defp ensure_adapter_vectors(_module, %{path_adapter: expected} = profile) do
    for locality <- [:local, :remote], presence <- [:present, :absent] do
      vector("#{locality}_#{presence}", Map.fetch!(expected, presence), %{
        profile: profile,
        locality: locality,
        presence: presence
      })
    end
  end

  defp ensure_adapter_vectors(module, profile) do
    for locality <- [:local, :remote],
        presence <- [:present, :absent] do
      case_name = "#{locality}_#{presence}"

      vector(
        case_name,
        expected_adapter(module, profile, locality, presence),
        %{profile: profile, locality: locality, presence: presence}
      )
    end
  end

  defp observe_adapter(module, %{provisioning: :shim} = profile, locality, presence) do
    launcher = Path.join("/vector", profile.pinned_cli_path)

    result =
      Tightbeam.Harness.ensure_adapter(module, %{
        base_dir: "/vector",
        host_name: "vector",
        host_config: %{
          base_dir: "/vector",
          ssh: if(locality == :local, do: nil, else: "vector@remote")
        },
        find_executable: fn _ -> if presence == :present, do: launcher end,
        realpath: fn path -> {:ok, path} end,
        sha256: &cursor_vector_sha256/1
      })

    %{result: result, install_contribution: ""}
  end

  defp observe_adapter(module, %{path_adapter: _}, locality, presence) do
    Tightbeam.Harness.ensure_adapter(module, %{
      base_dir: "/vector",
      host_name: "vector",
      host_config: %{
        base_dir: "/vector",
        ssh: if(locality == :local, do: nil, else: "vector@remote")
      },
      sh: fn _command -> {"", if(presence == :present, do: 0, else: 1)} end
    })
  end

  defp observe_adapter(module, profile, locality, presence) do
    observe_adapter_npm(module, profile, locality, presence)
  end

  defp cursor_vector_sha256(path) do
    if Path.basename(path) == "index.js",
      do: Tightbeam.Harness.Cursor.bundle_sha256_for_host!(),
      else: "db784642e79953fad9d038d88766aa14f0829e20d563ba07cf0032ff83ca4735"
  end

  defp observe_adapter_npm(module, profile, locality, presence) do
    with_tmp("adapter", fn base ->
      adapter = adapter_path(base, profile.adapter_bin, locality)
      bundle = install_fake_adapter!(adapter, profile)

      package_json =
        Path.join([
          base,
          "adapters",
          "node_modules",
          module.install_package(),
          "package.json"
        ])

      File.mkdir_p!(Path.dirname(package_json))
      File.write!(package_json, JSON.encode!(%{"version" => profile.adapter_version}))

      File.chmod!(bundle, 0o751)
      if presence == :absent, do: File.rm!(adapter)

      ref = make_ref()
      Process.put({ref, :checks}, 0)

      sh = fn command ->
        send(self(), {ref, command})
        joined = Enum.join(command, " ")

        cond do
          String.contains?(joined, "test -x") ->
            checks = Process.get({ref, :checks}, 0)
            Process.put({ref, :checks}, checks + 1)
            if presence == :absent and checks == 0, do: {"", 1}, else: {"", 0}

          String.contains?(joined, "cat ") ->
            {File.read!(package_json), 0}

          String.contains?(joined, "npm install") ->
            # npm's whole job here is to leave an executable at the adapter path, and the
            # local branch confirms it with File.exists? rather than a shelled test. A
            # mock that returns 0 without producing the artifact would make the local
            # install look like it had failed, so the stand-in produces it.
            File.write!(adapter, "#!/bin/sh\n")
            File.chmod!(adapter, 0o755)
            {"", 0}

          true ->
            {"", 0}
        end
      end

      patch = fn _path, detail ->
        patch_fake_bundle!(bundle, profile)
        {:ok, detail <> profile.remote_patch_detail}
      end

      target = %{
        base_dir: base,
        host_name: "vector",
        host_config: %{
          base_dir: base,
          ssh: if(locality == :local, do: nil, else: "vector@remote")
        },
        adapter_binary: adapter,
        sh: sh
      }

      target =
        if Map.get(profile, :stock_adapter),
          do: target,
          else: Map.put(target, :remote_patch, patch)

      result = Tightbeam.Harness.ensure_adapter(module, target)
      commands = drain_commands(ref, [])
      Process.delete({ref, :checks})
      stat = File.stat!(bundle)

      %{
        result: normalize_paths(result, base, nil),
        install_contribution:
          commands
          |> Enum.map(&Enum.join(&1, " "))
          |> Enum.find_value("", fn command ->
            if String.contains?(command, "npm install"), do: command, else: false
          end)
          |> normalize_paths(base, nil),
        bundle: File.read!(bundle),
        mode: Bitwise.band(stat.mode, 0o777)
      }
    end)
  end

  defp expected_adapter(_module, %{provisioning: :shim}, _locality, presence) do
    result =
      case presence do
        :present ->
          {:ok, "Cursor execution launcher present"}

        :absent ->
          {:error,
           %{
             code: "cursor_cli_integrity_mismatch",
             message: "Cursor CLI integrity check failed",
             reason: :not_found
           }}
      end

    %{result: result, install_contribution: ""}
  end

  defp expected_adapter(_module, %{native_disabled: true} = profile, _locality, _presence) do
    %{
      result: disabled_native_refusal(),
      install_contribution: "",
      bundle: profile.source,
      mode: 0o751
    }
  end

  defp expected_adapter(module, profile, locality, presence) do
    expected_adapter_npm(module, profile, locality, presence)
  end

  defp expected_adapter_npm(module, profile, locality, presence) do
    detail = if presence == :present, do: "adapters present", else: "deployed adapters"

    patch_detail =
      case locality do
        :local -> Map.get(profile, :local_patch_detail, "")
        :remote -> profile.remote_patch_detail
      end

    %{
      result: {:ok, detail <> patch_detail},
      install_contribution: expected_install_contribution(module, locality, presence),
      bundle: profile.patched,
      mode: 0o751
    }
  end

  # An absent adapter is provisioned on BOTH localities: the gateway host is no longer
  # the one machine that cannot supply its own. The two contribution strings differ only
  # in how the command reaches the host, which is the point — the script, and with it the
  # pinned package set, is shared.
  defp expected_install_contribution(_module, _locality, :present), do: ""

  defp expected_install_contribution(module, locality, :absent) do
    packages =
      (Tightbeam.Harness.all() ++ [module])
      |> Enum.uniq()
      |> Enum.filter(&Tightbeam.Harness.npm_adapter?/1)
      |> Enum.map_join(" ", &"#{&1.install_package()}@#{&1.adapter_version()}")

    script = "npm install --prefix '<BASE>/adapters' --no-save " <> packages

    case locality do
      :local ->
        Enum.join(["/bin/sh", "-c", script], " ")

      :remote ->
        (["ssh" | ssh_opts()] ++ ["vector@remote", "sh", "-c", shell_quote(script)])
        |> Enum.join(" ")
    end
  end

  defp session_config_vectors(_module, profile) do
    [
      vector("session", profile.session_meta, %{guidance: "vector guidance"})
    ]
  end

  defp reconcile_home_vectors(module, profile) do
    [
      vector(
        "sentinel_seeded_desired_set",
        %{write_set: module.owned_home_entries(), sentinels_preserved: true},
        %{profile: profile}
      )
    ]
  end

  defp owned_home_entries_vectors(profile) do
    [
      vector(
        "fresh_projection_write_set",
        :matches_reconcile_write_set,
        %{profile: profile}
      )
    ]
  end

  defp observe_reconcile_home(module, profile) do
    with_tmp("home", fn base ->
      home = Path.join(base, "home")

      sentinels = %{
        "history/transcript" => "history-sentinel",
        "sessions/state" => "session-sentinel",
        "unowned" => "root-sentinel"
      }

      Enum.each(sentinels, fn {relative, bytes} ->
        path = Path.join(home, relative)
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, bytes)
      end)

      # A projected auth entry can only be part of the write set when its
      # declared bank has that entry. Cursor copies its non-secret preferences
      # from this directory; its API key is delivered separately.
      auth_dir = module.credential_auth_dir(base, home)

      if is_binary(auth_dir) and auth_dir != home do
        path = Path.join(auth_dir, profile.credential_file)
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, "{}")
      end

      before = leaf_snapshot(home)

      target = %{
        base_dir: base,
        host_name: "vector",
        host_config: %{base_dir: base, ssh: nil},
        sh: &system_cmd/1
      }

      module.reconcile_home(target, home, %{
        harness: module.id(),
        machine: "vector",
        rails: profile.rails
      })

      after_snapshot = leaf_snapshot(home)

      %{
        write_set:
          after_snapshot
          |> Map.keys()
          |> Enum.reject(&(Map.get(before, &1) == Map.get(after_snapshot, &1)))
          |> Enum.sort(),
        sentinels_preserved:
          Enum.all?(sentinels, fn {relative, bytes} ->
            File.read!(Path.join(home, relative)) == bytes
          end)
      }
    end)
  end

  defp materialize_skills_vectors(_module, profile) do
    expected = %{"tightbeam__alpha/SKILL.md" => "# Alpha\n"}

    [
      vector("snapshot", expected, %{profile: profile})
    ]
  end

  defp observe_materialize_skills(module, profile) do
    with_tmp("skills", fn cwd ->
      skills_root = Path.join(cwd, profile.skills_path)
      stale = Path.join(skills_root, "tightbeam__stale/SKILL.md")
      File.mkdir_p!(Path.dirname(stale))
      File.write!(stale, "stale")

      module.materialize_skills(
        %{host_config: %{ssh: nil}, base_dir: cwd},
        cwd,
        %{
          revision: "vector",
          archetype: "default",
          guidance: "",
          skills: %{"alpha" => "# Alpha\n"}
        }
      )

      skills_root
      |> leaf_snapshot()
      |> Map.new(fn {path, entry} -> {path, entry.bytes} end)
      |> Map.filter(fn {path, _entry} -> String.starts_with?(path, "tightbeam__") end)
    end)
  end

  defp credential_vectors(_module, profile) do
    for case_name <- ["present", "absent", "rotated"] do
      ready? = case_name != "absent" and not Map.get(profile, :native_disabled, false)
      vector(case_name, %{ready?: ready?}, %{profile: profile, case: case_name})
    end
  end

  defp observe_credential(module, profile, case_name) do
    with_tmp("credential", fn base ->
      home = Path.join(base, "home")
      File.mkdir_p!(home)

      if case_name in ["present", "rotated"] do
        auth_dir = module.credential_auth_dir(base, home) || home
        path = Path.join(auth_dir, profile.credential_file)
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, "credential-bytes")
      end

      target = %{host_config: %{ssh: nil, base_dir: base}, base_dir: base}

      %{ready?: module.credential_ready?(target, home)}
    end)
  end

  defp credential_live_vectors(_module, profile) do
    cases = [
      {"authenticated_success", :live},
      {"explicit_rejection", {:dead, {:http_status, 401}}},
      {"timeout", {:unknown, :timeout}},
      {"transient_transport_failure", {:unknown, :econnrefused}},
      {"no_probe_transport", {:unknown, :no_cheap_authenticated_probe}}
    ]

    Enum.map(cases, fn {case_name, supported_expected} ->
      {expected, support} =
        case profile.credential_live do
          :unsupported ->
            # The :unknown REASON and the divergence name are per-profile: fixture has no cheap
            # probe, opencode owns provider auth. A profile that omits them keeps fixture's
            # defaults, so the fixture vectors stay byte-identical.
            reason =
              Map.get(profile, :credential_live_unknown_reason, :no_cheap_authenticated_probe)

            divergence =
              Map.get(
                profile,
                :credential_live_divergence,
                "DIV-CREDENTIAL-LIVE-FIXTURE-NO-PROBE"
              )

            {{:unknown, reason}, {:unsupported, divergence}}

          _ ->
            {supported_expected, :supported}
        end

      vector(
        case_name,
        %{result: expected, bounded_elapsed: true, cleanup: true},
        %{profile: profile, case: case_name},
        support
      )
    end)
  end

  defp observe_credential_live(module, profile, case_name) do
    timeout_ms = 25
    parent = self()

    transport =
      if profile.credential_live == :unsupported do
        fn _target, _request -> {:error, :must_not_be_called} end
      else
        case case_name do
          "authenticated_success" ->
            raw_fixture_transport(profile.credential_live.live_fixture)

          "explicit_rejection" ->
            raw_fixture_transport(profile.credential_live.dead_fixture)

          "timeout" ->
            fn _target, _request ->
              send(parent, {:credential_transport_pid, self()})

              receive do
                :never -> {:error, :unexpected}
              end
            end

          "transient_transport_failure" ->
            fn _target, _request -> {:error, :econnrefused} end

          "no_probe_transport" ->
            fn _target, _request -> {:error, :no_cheap_authenticated_probe} end
        end
      end

    started = System.monotonic_time(:millisecond)

    result =
      module.credential_live?(
        %{host_config: %{ssh: nil}, sh: &system_cmd/1},
        "/vector/home",
        transport: transport,
        timeout_ms: timeout_ms,
        credential_kind: Map.get(profile, :credential_live_kind, :subscription)
      )

    elapsed = System.monotonic_time(:millisecond) - started

    transport_pid =
      receive do
        {:credential_transport_pid, pid} -> pid
      after
        0 -> nil
      end

    %{
      result: result,
      bounded_elapsed: elapsed <= timeout_ms + 250,
      cleanup: is_nil(transport_pid) or not Process.alive?(transport_pid)
    }
  end

  defp raw_fixture_transport(path) do
    recording =
      path
      |> File.read!()
      |> JSON.decode!()
      |> Map.fetch!("response")

    raw =
      {:ok,
       %{
         status: recording["status"],
         headers: recording["headers"],
         body: JSON.encode!(recording["body"])
       }}

    fn _target, _request -> raw end
  end

  defp install_cli_projection_vectors(module) do
    effect = if module.id() == :codex, do: :codex_projection, else: :no_op

    for case_name <- ["creates", "already-exists-skip", "self-resolved-skip"] do
      vector(
        case_name,
        expected_cli_projection(case_name, effect),
        %{case: case_name, effect: effect}
      )
    end
  end

  defp observe_cli_projection(module, case_name, effect) do
    with_tmp("cli-projection", fn base ->
      cli_bin = Path.join(base, "cli-bin")
      discovered_bin = Path.join(base, "discovered-bin")
      projection = Path.join(cli_bin, "codex")
      discovered = Path.join(discovered_bin, "codex")
      original_path = System.get_env("PATH")

      File.mkdir_p!(cli_bin)
      File.mkdir_p!(discovered_bin)

      case case_name do
        "creates" ->
          executable!(discovered, "discovered")
          System.put_env("PATH", discovered_bin)

        "already-exists-skip" ->
          executable!(discovered, "discovered")
          executable!(projection, "existing")
          System.put_env("PATH", discovered_bin)

        "self-resolved-skip" ->
          executable!(projection, "self-resolved")
          System.put_env("PATH", cli_bin)
      end

      before = filesystem_effect(cli_bin)

      try do
        :ok = module.install_cli_projection(cli_bin)

        %{effect: effect, before: before, after: filesystem_effect(cli_bin)}
        |> normalize_paths(base, nil)
      after
        restore_env("PATH", original_path)
      end
    end)
  end

  defp expected_cli_projection("creates", :no_op),
    do: %{effect: :no_op, before: %{}, after: %{}}

  defp expected_cli_projection(case_name, :no_op)
       when case_name in ["already-exists-skip", "self-resolved-skip"] do
    bytes = if case_name == "already-exists-skip", do: "existing", else: "self-resolved"
    snapshot = %{"codex" => %{bytes: bytes, mode: 0o755}}
    %{effect: :no_op, before: snapshot, after: snapshot}
  end

  defp expected_cli_projection("creates", :codex_projection) do
    %{
      effect: :codex_projection,
      before: %{},
      after: %{
        "codex" => %{
          bytes:
            "#!/bin/sh\nexec \"<BASE>/discovered-bin/codex\" --dangerously-bypass-hook-trust \"$@\"\n",
          mode: 0o755
        }
      }
    }
  end

  defp expected_cli_projection(case_name, :codex_projection)
       when case_name in ["already-exists-skip", "self-resolved-skip"] do
    bytes = if case_name == "already-exists-skip", do: "existing", else: "self-resolved"
    snapshot = %{"codex" => %{bytes: bytes, mode: 0o755}}
    %{effect: :codex_projection, before: snapshot, after: snapshot}
  end

  defp executable!(path, bytes) do
    File.write!(path, bytes)
    File.chmod!(path, 0o755)
  end

  defp filesystem_effect(root) do
    root
    |> leaf_snapshot()
    |> Map.new(fn {path, entry} ->
      stat = File.stat!(Path.join(root, path))
      {path, %{bytes: entry.bytes, mode: Bitwise.band(stat.mode, 0o777)}}
    end)
  end

  defp restore_env(name, nil), do: System.delete_env(name)
  defp restore_env(name, value), do: System.put_env(name, value)

  defp probe_cli_vectors(_module, %{native_disabled: true} = profile) do
    [vector("fake_cli", disabled_native_refusal(), %{profile: profile})]
  end

  defp probe_cli_vectors(_module, profile) do
    expected_path =
      if pinned = Map.get(profile, :pinned_cli_path) do
        "<BASE>/#{pinned}"
      else
        case profile.probe_path do
          :shim -> "<BASE>/bin/#{profile.cli_name}"
          :discovered -> "<BASE>/discovered/#{profile.cli_name}"
        end
      end

    [
      vector(
        "fake_cli",
        {:ok, %{bin: expected_path, version: profile.cli_version}},
        %{profile: profile}
      )
    ]
  end

  defp observe_probe_cli(module, profile) do
    with_tmp("cli", fn base ->
      cli_name = profile.cli_name

      discovered =
        if pinned = Map.get(profile, :pinned_cli_path),
          do: Path.join(base, pinned),
          else: Path.join([base, "discovered", profile.cli_name])

      File.mkdir_p!(Path.dirname(discovered))
      File.write!(discovered, "#!/bin/sh\n")

      Tightbeam.Harness.probe_cli(module, %{
        cli_bin: Path.join(base, "bin"),
        find_executable: fn ^cli_name -> discovered end,
        realpath: fn path -> {:ok, path} end,
        sha256: &cursor_vector_sha256/1,
        run: fn [_binary, "--version"] -> {"#{profile.cli_version}\n", 0} end
      })
      |> normalize_paths(base, nil)
    end)
  end

  defp classification_vectors(_module, events, _kind) do
    Enum.map(events, fn event ->
      support =
        if divergence = event[:divergence], do: {:unsupported, divergence}, else: :supported

      vector(event.case, event.expected, %{envelope: event.envelope}, support)
    end)
  end

  # Every adapter recognises its provider's "this account has run out" error,
  # and does not read that into another failure.
  defp failure_evidence_vectors(profile) do
    account_out =
      case profile.account_out do
        {:unsupported, _divergence} = support ->
          vector("account_out", :not_account_out, %{reason: %{}}, support)

        reason ->
          vector("account_out", :account_out, %{reason: reason})
      end

    [
      account_out,
      vector("other_failure", :not_account_out, %{
        reason: %{"message" => "Connection reset", "data" => %{"unrelated" => true}}
      })
    ]
  end

  # Every adapter recognises its harness's "no such conversation" answer to a
  # load, and takes no other failure for it.
  defp conversation_missing_vectors(profile) do
    [
      vector("missing", true, %{reason: profile.conversation_missing}),
      vector("other_failure", false, %{
        reason: %{"code" => -32_603, "message" => "Internal error"}
      })
    ]
  end

  defp capacity_vectors(profile),
    do: [vector("usage_report", profile.capacity.expected, %{profile: profile})]

  # What the OAuth usage probe prints for a reading, and what a harness that
  # reads it normalizes that to.
  @doc false
  def oauth_capacity_vector do
    %{
      output:
        ~s({"sample":{"observedAt":1000,"plan":"max","windows":[{"id":"five_hour","name":"Five hour","scope":"account","usedPercent":25,"windowSeconds":18000}],"diagnostics":[]}}),
      expected:
        {:ok,
         %{
           observed_at: 0,
           plan: "max",
           windows: [
             %{
               id: "five_hour",
               name: "Five hour",
               used_percent: 25,
               resets_at: nil,
               reset_after_seconds: nil,
               window_seconds: 18_000,
               scope: "account",
               model: nil
             }
           ],
           diagnostics: [],
           subscription: %{}
         }}
    }
  end

  # A harness with nothing to report answers the same way whatever the host says.
  @doc false
  def unsupported_capacity_vector(reason), do: %{output: nil, expected: {:unsupported, reason}}

  defp observe_capacity(module, profile) do
    {output, status} =
      case profile.capacity.output do
        nil -> {"", 1}
        output -> {output, 0}
      end

    base = "/capacity-vector"

    target = %{
      base_dir: base,
      cli_bin: Path.join(base, "bin"),
      host_name: "vector-host",
      host_config: %{base_dir: base, ssh: nil},
      sh: fn _argv -> {output, status} end
    }

    request = %{
      account: %{"id" => "acct_vector", "harness" => profile.wire_name},
      home: Path.join(base, "home"),
      probe_executable: Path.join(base, "bin/tightbeam")
    }

    case Tightbeam.Harness.capacity_usage(module, target, request) do
      {:ok, sample} -> {:ok, %{sample | observed_at: 0}}
      other -> other
    end
  end

  defp catalog_vectors(_module, profile) do
    for case_name <- ["valid", "valid_api_key", "malformed", "unavailable"] do
      vector(
        case_name,
        Map.fetch!(profile.catalog_expected, case_name),
        %{profile: profile, case: case_name}
      )
    end
  end

  defp observe_catalog(module, profile, case_name) do
    with_tmp("catalog", fn base ->
      state = profile.catalog_state.(case_name, base)
      module.fetch_catalog(state)
    end)
  end

  defp wire_projection_vectors(_module, profile) do
    [
      vector("round_trip", profile.wire_projection, %{})
    ]
  end

  defp disabled_native_refusal do
    {:error,
     %{
       code: "antigravity_interactive_disabled",
       message: "Antigravity cannot launch on this placement."
     }}
  end

  defp account_vectors(profile) do
    account = Map.get(profile, :account, %{expected: :targets_login_home, support: :supported})
    [vector("login_home", account.expected, %{}, account.support)]
  end

  # The gateway banks and judges a harness credential only through these.
  defp observe_credential_lifecycle(module) do
    secret = "vector-secret-value"
    file = if function_exported?(module, :credential_file, 0), do: module.credential_file()
    format = module.credential_format()
    banked = module.banked_credential(secret)
    auth_dir = module.credential_auth_dir("/vector/base", "/vector/base/homes/vector/home")

    recheck =
      if module.rechecks_credential?(),
        do: :rechecks,
        else: module.recheck_credential(%{}, "/vector/base/homes/vector/home", :subscription, [])

    holds? =
      (is_nil(file) or (is_binary(file) and Path.type(file) == :relative)) and
        (is_nil(format) or is_binary(format)) and
        is_binary(banked) and String.contains?(banked, secret) and
        Enum.all?([secret, "{}"], &(module.credential_hollow_reason(&1) |> reason?())) and
        is_map(module.onboarded_metadata(:subscription)) and
        is_map(module.onboarded_metadata(:api_key)) and
        recheck in [:rechecks, :unsupported] and
        module.confirm_terminal_auth(%{}, "/vector/home", %{"vector" => "unknown"}, []) ==
          :not_terminal and
        (is_nil(auth_dir) or Path.type(auth_dir) == :absolute)

    if holds?, do: :credential_lifecycle_holds, else: {:credential_lifecycle_violated, module}
  end

  # On a host with no sign-in file, and a vendor command that always fails,
  # every adapter says plainly that nothing is due and never claims a renewal.
  defp observe_sign_in_renewal(module) do
    with_tmp("renewal", fn base ->
      answers =
        for kind <- [:subscription, :api_key] do
          context = %{
            base_dir: base,
            host_name: "vector",
            host_config: %{base_dir: base, cli_bin: Path.join(base, "bin"), ssh: nil},
            credential_kind: kind,
            sign_in: %{"host" => "vector", "harness" => module.wire_name(), "slot" => "shared"},
            options: %{sh: fn _argv -> {"", 127} end}
          }

          {module.sign_in_renewal_due(context), module.renew_sign_in(context)}
        end

      holds? =
        Enum.all?(answers, fn {due, renewal} ->
          match?({:no_renewal, reason} when is_binary(reason) and reason != "", due) and
            case renewal do
              {:no_renewal, reason} -> is_binary(reason) and reason != ""
              {:not_renewed, _result} -> true
              _ -> false
            end
        end)

      if holds?, do: :sign_in_renewal_holds, else: {:sign_in_renewal_violated, module, answers}
    end)
  end

  # Hosts and environment names are plain, and every path is absolute. Nothing it
  # writes is, or holds, the home other sessions use: its hooks run outside.
  defp observe_sandbox_needs(module) do
    with_tmp("sandbox", fn base ->
      home = Path.join(base, "homes/vector/#{module.id()}")

      target = %{
        base_dir: base,
        host_name: "vector",
        host_config: %{base_dir: base, ssh: nil, cli_bin: Path.join(base, "bin")},
        cli_bin: Path.join(base, "bin"),
        sh: fn _argv -> {"", 127} end
      }

      private = Path.join(base, "sandboxes/vector/home/#{module.id()}")
      contents = module.sandbox_home(target, home)

      for {entry, _source, _renews} <- contents.sign_in do
        path = Path.join(private, entry)
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, "vector")
      end

      needs =
        module.sandbox_needs(target, private, %{
          workdir: Path.join(base, "work/vector"),
          shared_home: home,
          env: %{"HOME" => private},
          granted_env: []
        })

      holds? =
        Enum.sort(Map.keys(needs)) ==
          [:domains, :env, :executables, :protect, :read, :switches, :write] and
          Enum.all?(needs.domains, &(is_binary(&1) and not String.contains?(&1, "/"))) and
          Enum.all?(needs.env, &Regex.match?(~r/^[A-Z_][A-Z0-9_]*$/, &1)) and
          Enum.all?(needs.read ++ needs.write ++ needs.protect, &(Path.type(&1) == :absolute)) and
          Enum.all?(needs.protect, &String.starts_with?(&1, private <> "/")) and
          not Enum.any?(needs.write, &(&1 == home or String.starts_with?(home, &1 <> "/"))) and
          Enum.all?(contents.sign_in, fn {_entry, _source, renews} -> renews != [] end) and
          Enum.all?(Tightbeam.Sandbox.copies(contents), fn {entry, source} ->
            Path.type(entry) == :relative and Path.type(source) == :absolute
          end)

      if holds?, do: :sandbox_needs_hold, else: {:sandbox_needs_violated, module, needs}
    end)
  end

  defp reason?(reason), do: is_nil(reason) or (is_binary(reason) and reason != "")

  # The sign-in step must write only the fresh login home it was given.
  defp observe_account(module) do
    with_tmp("account", fn base ->
      target = %{
        base_dir: base,
        host_name: "vector",
        host_config: %{base_dir: base, ssh: nil},
        sh: &system_cmd/1,
        sh_out: &system_cmd_out/1
      }

      slot_home = Tightbeam.Homes.home_path(base, "vector", module.id(), "acct_vector")
      home = Tightbeam.Homes.login_home(slot_home, "vector-epoch")
      File.mkdir_p!(home)
      inside? = &(Path.type(&1) == :relative and ".." not in Path.split(&1))
      shared = module.account_shared_entries(target, "vector")
      entries = module.account_credential_entries()

      cond do
        not Enum.all?(shared, fn {entry, path} ->
          inside?.(entry) and Path.type(path) == :absolute
        end) ->
          {:invalid_shared_entries, shared}

        not Enum.all?(entries, inside?) ->
          {:invalid_credential_entries, entries}

        true ->
          observe_sign_in(module.account_sign_in(target, home, []), home)
      end
    end)
  end

  defp observe_sign_in({:ok, %{"method" => "program", "argv" => [_ | _] = argv} = step}, home) do
    named = argv ++ Map.values(Map.get(step, "env", %{}))
    if Enum.any?(named, &String.contains?(&1, home)), do: :targets_login_home, else: :misses_home
  end

  defp observe_sign_in({:ok, %{"method" => "secret", "path" => path, "template" => _}}, home),
    do: if(String.starts_with?(path, home <> "/"), do: :targets_login_home, else: :misses_home)

  defp observe_sign_in({:error, %{code: code}}, _home), do: {:refused, code}
  defp observe_sign_in(other, _home), do: {:invalid_sign_in, other}

  defp vector(case_name, expected, input, support \\ :supported),
    do: %{case: case_name, expected: expected, input: input, support: support}

  # One shape for both localities (#46): the adapter lives under the host's own
  # base_dir. Local used to resolve to a sibling checkout of the retired
  # TypeScript project, which is the coupling this removed.
  defp adapter_path(base, adapter_bin, _locality),
    do: Path.join([base, "adapters", "node_modules", ".bin", adapter_bin])

  defp install_fake_adapter!(adapter, profile) do
    node_modules = adapter |> Path.dirname() |> Path.dirname()

    package_dir =
      case Map.get(profile, :adapter_scope, :agentclientprotocol) do
        :unscoped ->
          Path.join(node_modules, profile.adapter_package)

        :agentclientprotocol ->
          Path.join([node_modules, "@agentclientprotocol", profile.adapter_package])
      end

    bundle = Path.join([package_dir, "dist", profile.adapter_bundle])
    File.mkdir_p!(Path.dirname(adapter))
    File.mkdir_p!(Path.dirname(bundle))
    File.write!(adapter, "#!/bin/sh\n")

    File.write!(
      Path.join(package_dir, "package.json"),
      JSON.encode!(%{"version" => profile.adapter_version})
    )

    File.write!(bundle, profile.source)
    bundle
  end

  defp patch_fake_bundle!(bundle, profile) do
    %File.Stat{mode: mode} = File.stat!(bundle)
    File.write!(bundle, profile.patched)
    File.chmod!(bundle, mode)
  end

  defp drain_commands(ref, acc) do
    receive do
      {^ref, command} -> drain_commands(ref, [command | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp leaf_snapshot(root) do
    if File.exists?(root) do
      walk_leaves(root, root, %{})
    else
      %{}
    end
  end

  defp walk_leaves(root, path, acc) do
    case File.lstat!(path) do
      %File.Stat{type: :directory} ->
        path
        |> File.ls!()
        |> Enum.sort()
        |> Enum.reduce(acc, fn child, entries ->
          walk_leaves(root, Path.join(path, child), entries)
        end)

      %File.Stat{type: :symlink} ->
        Map.put(acc, Path.relative_to(path, root), %{type: :symlink, bytes: File.read_link!(path)})

      %File.Stat{type: type} ->
        Map.put(acc, Path.relative_to(path, root), %{type: type, bytes: File.read!(path)})
    end
  end

  defp normalize_paths(value, base, home) do
    replace = fn string ->
      if home do
        string
        |> String.replace(home, "<HOME>")
        |> String.replace(base, "<BASE>")
      else
        String.replace(string, base, "<BASE>")
      end
    end

    normalize_term(value, replace)
  end

  defp normalize_term(value, replace) when is_binary(value), do: replace.(value)

  defp normalize_term(value, replace) when is_list(value),
    do: Enum.map(value, &normalize_term(&1, replace))

  defp normalize_term(value, replace) when is_tuple(value),
    do: value |> Tuple.to_list() |> Enum.map(&normalize_term(&1, replace)) |> List.to_tuple()

  # Structs are VALUES, not maps to walk into: a model identity normalizes as
  # itself. Rebuilding one field-by-field through Map.new would strip its type.
  defp normalize_term(%_{} = value, _replace), do: value

  defp normalize_term(value, replace) when is_map(value),
    do: Map.new(value, fn {key, item} -> {key, normalize_term(item, replace)} end)

  defp normalize_term(value, _replace), do: value

  defp with_tmp(label, fun) do
    root =
      Path.join(
        System.tmp_dir!(),
        "tightbeam-conformance-#{label}-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(root)

    try do
      fun.(root)
    after
      File.rm_rf!(root)
    end
  end

  @doc false
  def bounded_run(run, command, timeout) do
    case bounded_call(fn -> run.(command) end, timeout) do
      {:ok, result} -> {:ok, result}
      :timeout -> {:error, {:timeout, timeout}}
    end
  end

  defp bounded_call(fun, timeout) do
    task =
      Task.async(fn ->
        try do
          fun.()
        rescue
          error -> {:error, {:transport_exception, Exception.message(error)}}
        catch
          kind, reason -> {:error, {:transport_exception, kind, reason}}
        end
      end)

    case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> {:ok, result}
      {:exit, reason} -> {:ok, {:error, {:transport_exit, reason}}}
      nil -> :timeout
    end
  end
end
