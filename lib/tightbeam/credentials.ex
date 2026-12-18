defmodule Tightbeam.Credentials do
  require Logger

  @moduledoc """
  Per-machine credential onboarding and lifecycle.

  This process is deliberately not a refresher. Each harness owns and rotates
  its credential in its exact Tightbeam home. A Claude subscription is Claude
  Code's own `.credentials.json`: an OAuth record with a refresh token. A Claude API
  key is a bare secret in the same filename and remains environment-injected.
  Tightbeam never infers expiry from stored bytes or metadata. Only a provider
  401 observed while using the credential establishes that it is dead.

  A host holds ONE active credential per provider, of either KIND: an API key or
  a subscription token. The kind is recorded in that provider's
  `credential.json` and is the single authority on how the credential is used—
  which environment variable carries it, which header a probe sends, whether
  rotation is even a concept. Nothing anywhere infers the kind from the
  credential file's name or shape.

  Rotation posture is a property of the kind, not of the provider: API keys are
  static, so they have no refresh and no single-writer constraint. Subscription
  credentials are self-rotating in place and therefore single-writer for both
  Claude and Codex.
  """

  use GenServer

  alias Tightbeam.{CommandEdge, ErrorDiagnostic, Harness, Homes, LocalOpenAi.Providers, Rails}
  alias Tightbeam.CommandEdge.CredentialPark

  @ssh_opts ["-o", "BatchMode=yes", "-o", "ConnectTimeout=5"]
  @status_budget_ms 5_000
  @status_cleanup_ms 500
  @fixture_provider? Application.compile_env(:tightbeam, :fixture_harness, false)

  @type provider ::
          :openai | :anthropic | :cursor | :opencode_go | :local_openai | :fixture_provider
  @type kind :: :api_key | :subscription
  @type status ::
          :onboarded
          | {:needs_onboarding, term()}
          | {:unavailable, %{host: String.t(), provider: provider(), reason: term()}}
          | {:pending, status() | nil}

  @doc "Start one lifecycle owner for this machine."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "The harness wire name whose adapter signs in accounts for a credential provider."
  def account_harness(provider) do
    case Harness.account_module(provider) do
      nil -> nil
      module -> module.wire_name()
    end
  end

  @doc "Resolve an account's credential home on its owning host."
  def account_target(config, %{"host" => host, "harness" => harness, "slot" => slot}) do
    with {:ok, target} <- Tightbeam.Placement.account_target(config, host) do
      module = Harness.parse!(harness)
      slot_home = Homes.home_path(target.host_config.base_dir, host, module.id(), slot)
      home = resolved_home(config, target, module.id(), slot)
      {:ok, %{target: target, home: home, slot_home: slot_home}}
    end
  end

  @doc false
  def resolved_home(config, target, harness, slot) do
    slot_home = Homes.home_path(target.host_config.base_dir, target.host_name, harness, slot)

    pointer =
      if Map.get(config, :provider_accounts_enabled, false) do
        Tightbeam.ProviderAccounts.committed_home(
          Map.get(config, :db, Tightbeam.DB),
          target.host_name,
          harness,
          slot
        )
      end

    pointer = pointer || legacy_shared_home_pointer(target, harness, slot)
    verified_login_home(pointer, slot_home)
  end

  defp verified_login_home(%{epoch: epoch, path: path}, slot_home)
       when is_binary(epoch) and is_binary(path) do
    if Path.basename(epoch) == epoch and epoch not in ["", ".", ".."] and
         Homes.login_home(slot_home, epoch) == path,
       do: path,
       else: slot_home
  end

  defp verified_login_home(_pointer, slot_home), do: slot_home

  # Before provider accounts, only Claude's native sign-in recorded its login
  # home in the provider's credential metadata.
  defp legacy_shared_home_pointer(target, :claude, "shared"),
    do: legacy_claude_home_pointer(target)

  defp legacy_shared_home_pointer(_target, _harness, _slot), do: nil

  defp legacy_claude_home_pointer(target) do
    state = %{
      base_dir: target.host_config.base_dir,
      machine: target.host_name,
      ssh: target.host_config.ssh,
      ssh_bin: "ssh",
      sh: Map.get(target, :sh_out) || target.sh
    }

    result =
      if is_nil(state.ssh),
        do: read_local_metadata(state, :anthropic),
        else: read_remote_metadata(state, :anthropic)

    case result do
      {:ok, metadata} -> metadata_claude_home(metadata)
      _ -> nil
    end
  end

  defp metadata_claude_home(%{"nativeHome" => %{"epoch" => epoch, "path" => path}}),
    do: %{epoch: epoch, path: path}

  defp metadata_claude_home(_metadata), do: nil

  @doc """
  Run an idle account writer. Build argv only after reserving the slot and
  checking that the home and supplied sign-in generation are still current.
  """
  def with_idle_account_writer(config, account, command, opts \\ [])
      when is_function(command, 1) do
    with {:ok, %{target: target, slot_home: slot_home} = context} <-
           account_target(config, account) do
      db = Map.get(config, :db, Tightbeam.DB)
      key = "#{account["harness"]}:#{account["slot"]}@#{account["host"]}"
      harness = Harness.parse!(account["harness"]).id()

      build = fn ->
        home = resolved_home(config, target, harness, account["slot"])

        if home == context.home and writer_sign_in_current?(db, account) do
          command.(%{context | home: home})
        else
          {:error, :account_writer_target_changed}
        end
      end

      Tightbeam.AccountWriter.run(db, key, target, slot_home, build, opts)
    end
  end

  defp writer_sign_in_current?(db, %{"id" => id, "signedInAt" => signed_in_at}) do
    match?(%{"signedInAt" => ^signed_in_at}, Tightbeam.ProviderAccountRows.get(db, id))
  end

  defp writer_sign_in_current?(_db, _account), do: true

  @doc false
  def remove_account(config, id, delete) when delete in [nil, false] do
    result = Tightbeam.ProviderAccounts.remove(Map.get(config, :db, Tightbeam.DB), id)
    if result == {:ok, :ok}, do: notify_account_capacity(config, id, :removed)
    result
  end

  def remove_account(config, id, true) do
    alias Tightbeam.ProviderAccounts

    db = Map.get(config, :db, Tightbeam.DB)

    # A removed account is no longer served, so find its login home by its ID.
    with %{"harness" => harness} = account <- ProviderAccounts.get(db, id),
         module when not is_nil(module) <- Harness.known_module(harness),
         {:ok, %{slot_home: slot_home}} <- account_target(config, account),
         home = verified_login_home(ProviderAccounts.login_home_of(db, id), slot_home),
         :ok <- credential_removal_supported(module, home, slot_home),
         {:ok, :ok} <-
           if(account["loginState"] == "removed",
             do: {:ok, :ok},
             else: ProviderAccounts.remove(db, id)
           ) do
      case with_idle_account_writer(config, account, fn _context ->
             paths = Enum.map(module.account_credential_entries(), &Path.join(home, &1))
             ["/bin/rm", "-rf", "--" | paths]
           end) do
        {:ok, {_output, status}} ->
          notify_account_capacity(config, id, :removed)
          if status == 0, do: {:ok, :ok}, else: {:error, :credential_removal_failed}

        {:error, _} = error ->
          error
      end
    else
      {:ok, {:error, reason}} -> {:error, reason}
      {:error, _} = error -> error
      _ -> {:error, :unknown_account}
    end
  end

  def remove_account(_config, _id, _delete), do: {:error, :invalid_delete_credential}

  # A login kept in the slot home is deleted as files, as before accounts had
  # their own login homes. A sign-in home is deleted the way its adapter says.
  defp credential_removal_supported(_module, home, home), do: :ok

  defp credential_removal_supported(module, _home, _slot_home) do
    case Harness.account_credential_removal(module) do
      :files -> :ok
      {:refuse, reason} -> {:error, reason}
    end
  end

  @doc "Read the provider's current account response without refreshing the credential."
  def verify_account(
        config,
        %{"kind" => kind, "loginState" => state} = account
      )
      when kind in ["subscription", "api_key"] and state != "removed" do
    case account_liveness(config, account) do
      :live -> {:verified, "live"}
      {:dead, _} -> {:verified, "rejected_by_provider"}
      {:unknown, _} -> {:verified, "unknown"}
      :file_unavailable -> {:verified, "file_unavailable"}
      {:error, _} = error -> error
    end
  end

  def verify_account(_config, _account), do: {:error, :unknown_account}

  def account_login_rejected?(config, %{"kind" => "subscription"} = account) do
    account_liveness(config, account) == {:dead, {:http_status, 401}}
  end

  def confirm_claimed_account_rejection?(config, %{
        account_id: id,
        account_signed_in_at: signed_in_at,
        account_slot: slot
      }) do
    case Tightbeam.ProviderAccounts.get(Map.get(config, :db, Tightbeam.DB), id) do
      %{
        "signedInAt" => ^signed_in_at,
        "slot" => ^slot,
        "kind" => "subscription",
        "loginState" => "signed_in"
      } = account ->
        account_login_rejected?(config, account)

      %{
        "signedInAt" => ^signed_in_at,
        "slot" => ^slot,
        "kind" => "subscription",
        "loginState" => "needs_sign_in",
        "loginReason" => "rejected_by_provider"
      } ->
        # A terminal adapter event may already have confirmed this same epoch.
        # The terminal transaction still requires the durable login failure.
        true

      _ ->
        false
    end
  end

  def confirm_claimed_account_rejection?(_config, _turn), do: false

  defp account_liveness(config, %{"harness" => harness, "kind" => kind} = account) do
    with {:ok, %{target: target, home: home}} <- account_target(config, account) do
      module = Harness.parse!(harness)
      credential_kind = decode_kind(kind)

      transport =
        Map.get(
          config,
          :account_credential_transport,
          &Tightbeam.Harness.Support.credential_transport/2
        )

      if module.credential_ready?(target, home) do
        module.credential_live?(target, home,
          credential_kind: credential_kind,
          transport: transport
        )
      else
        :file_unavailable
      end
    end
  end

  @doc "Resolve the lifecycle owner registered for a machine."
  @spec server(String.t()) :: GenServer.server()
  def server(machine) do
    local_machine =
      Application.get_env(:tightbeam, :local_host_name) ||
        (
          {:ok, name} = :inet.gethostname()
          List.to_string(name)
        )

    case machine == local_machine do
      true -> __MODULE__
      false -> {:global, {__MODULE__, machine}}
    end
  end

  @doc "Read lifecycle and canonical credential health without refreshing."
  @spec status(provider(), GenServer.server()) :: status()
  def status(provider, server \\ __MODULE__) do
    deadline = System.monotonic_time(:millisecond) + @status_budget_ms

    try do
      case GenServer.call(server, {:status, provider, deadline}, @status_budget_ms) do
        {:pending, nil} = pending -> pending
        {:pending, last} -> last
        other -> other
      end
    catch
      :exit, {:timeout, _} -> {:pending, nil}
    end
  end

  defp unavailable(host, provider, reason),
    do: {:unavailable, %{host: host, provider: provider, reason: reason}}

  defp unanswered(state, provider), do: {:pending, state.last_status[provider]}

  @doc """
  The KIND of credential this machine holds for a provider, or `:none`.

  `:none` is the ABSENCE of a credential, not a verdict on one: a revoked
  credential still has a kind, and reporting it is what lets an operator
  tell "the API key stopped working" from "nothing is installed here".
  """
  @spec kind(provider(), GenServer.server()) :: kind() | :none | {:error, term()}
  def kind(provider, server \\ __MODULE__),
    do: GenServer.call(server, {:kind, provider})

  @doc """
  The recorded kind under a LOCAL base dir, without the lifecycle owner.

  For callers that already hold a base dir on this machine and run outside the
  supervision tree—the e2e preflight, mix tasks. Remote hosts must go through
  `kind/2`, whose owner holds the ssh destination.
  """
  @spec kind_at(String.t(), provider()) :: kind() | :none
  def kind_at(base_dir, provider) do
    kind_at(base_dir, local_machine_name(), provider)
  end

  @spec kind_at(String.t(), String.t(), provider()) :: kind() | :none
  # The fallbacks below are existing policy and stay. Absent metadata is a legacy
  # home and needs no note; metadata that exists but cannot be used is logged with
  # its cause, so the fallback is not mistaken for what the file said.
  def kind_at(base_dir, machine, provider) do
    path = metadata_path(base_dir, machine, provider)

    case File.read(path) do
      {:ok, bytes} ->
        case JSON.decode(bytes) do
          {:ok, metadata} when is_map(metadata) ->
            if native_claude_login?(base_dir, machine, provider, metadata) or
                 credential_present_at?(base_dir, machine, provider),
               do: decode_kind(metadata["kind"]),
               else: :none

          {:ok, _other} ->
            kind_fallback(provider, path, :none, "is not a JSON object")

          {:error, error} ->
            kind_fallback(provider, path, :none, "is not valid JSON: #{json_error_text(error)}")
        end

      {:error, :enoent} ->
        if credential_present_at?(base_dir, machine, provider), do: :subscription, else: :none

      {:error, reason} ->
        fallback =
          if credential_present_at?(base_dir, machine, provider), do: :subscription, else: :none

        kind_fallback(
          provider,
          path,
          fallback,
          "could not be read: #{:file.format_error(reason)}"
        )
    end
  end

  defp kind_fallback(provider, path, fallback, cause) do
    Logger.warning("credential kind for #{provider} fell back to #{fallback}: #{path} #{cause}")
    fallback
  end

  defp json_error_text({:invalid_byte, offset, _byte}), do: "invalid byte at offset #{offset}"
  defp json_error_text({:unexpected_end, offset}), do: "unexpected end at offset #{offset}"

  defp json_error_text({:unexpected_sequence, offset, _bytes}),
    do: "unexpected sequence at offset #{offset}"

  @doc "Run the provider flow through the serialized gate/stop/write/start/resume lifecycle."
  @spec onboard(provider(), GenServer.server()) :: :ok | {:error, term()}
  def onboard(provider, server \\ __MODULE__),
    do: GenServer.call(server, {:onboard, provider}, :infinity)

  @doc "Re-verify the existing Claude or Codex credential without a sign-in or credential write."
  def recheck(provider, server \\ __MODULE__),
    do: GenServer.call(server, {:recheck, provider}, :infinity)

  @doc "Credential readiness for admission, retrying a stale verification failure."
  def admission_status(provider, server \\ __MODULE__) do
    case status(provider, server) do
      {:needs_onboarding, {:present_but_unverified, _}} when provider in [:anthropic, :openai] ->
        case recheck(provider, server) do
          :ok ->
            :onboarded

          {:error, {:credential_verification_unavailable, {reason, :refresh_token_present}}}
          when reason in [:credential_expired, :credential_expiry_unknown] ->
            :onboarded

          _ ->
            status(provider, server)
        end

      status ->
        status
    end
  end

  @doc false
  def verify_banked_credential(config, provider, machine, kind)
      when provider in [:anthropic, :openai] do
    with {:ok, target} <- Tightbeam.Placement.account_target(config, machine) do
      home = resolved_home(config, target, harness_id(provider), "shared")

      opts = [
        transport:
          Map.get(
            config,
            :account_credential_transport,
            &Tightbeam.Harness.Support.credential_transport/2
          )
      ]

      liveness =
        case provider do
          :anthropic ->
            Tightbeam.Harness.Claude.recheck_credential(target, home, kind, opts)

          :openai ->
            Tightbeam.Harness.Codex.credential_live?(
              target,
              home,
              opts |> Keyword.put(:credential_kind, kind) |> Keyword.put(:check_expiry, true)
            )
        end

      case liveness do
        :live -> :ok
        {:dead, reason} -> {:error, {:credential_rejected, reason}}
        {:unknown, reason} -> {:error, {:credential_verification_unavailable, reason}}
      end
    end
  end

  @doc "Begin an interactive CLI onboarding lease after gating new work, without stopping the serving runtime."
  @spec begin_onboard(provider(), GenServer.server()) ::
          {:ok, String.t(), String.t()} | {:error, term()}
  def begin_onboard(provider, server \\ __MODULE__),
    do: GenServer.call(server, {:begin_onboard, provider}, :infinity)

  @doc false
  def begin_native_claude_onboard(server, executable),
    do: GenServer.call(server, {:begin_onboard, :anthropic, {:native_cli, executable}}, :infinity)

  @doc false
  def native_claude_executable(config, host) do
    alias Tightbeam.Harness.{Claude, ClaudeCli, Support}
    alias Tightbeam.Placement

    # Quick setup asks for sign-in right after the gateway answers, while the
    # boot readiness task may still be installing the adapter this probe runs.
    # Wait out that install before probing.
    with {:ok, target} <- Placement.account_target(config, host),
         :ok <- Tightbeam.Spinup.Flight.await(host) do
      root = Path.join(target.host_config.base_dir, "adapters")
      adapter = Map.get(target, :adapter_binary) || Claude.installed_adapter(root)

      pin =
        config
        |> Map.get(:db, Tightbeam.DB)
        |> Placement.env_overlays(host, Claude.wire_name())
        |> Enum.find_value(fn
          %{name: "CLAUDE_CODE_EXECUTABLE", value: value} ->
            "CLAUDE_CODE_EXECUTABLE=" <> Support.shell_quote(value) <> " "

          _ ->
            nil
        end)

      script =
        native_claude_path_prefix(config, host) <>
          (pin || "") <>
          "exec " <>
          Enum.map_join(ClaudeCli.selection_args(adapter, ""), " ", &Support.shell_quote/1)

      command = Support.catalog_probe_argv(target.host_config.ssh, script)
      # The answer is the probe's stdout. Satellite shells can chatter on stderr
      # (startup warnings, ssh notices), which must not land inside the JSON.
      runner = Map.get(config, :sh_out) || Map.get(config, :sh) || (&Support.system_cmd_out/1)

      with {:ok, {output, 0}} <- Support.bounded_run(runner, command, 10_000),
           {:ok, %{"command" => [executable]}} <- ClaudeCli.selection_result(output, host),
           true <- Path.type(executable) == :absolute do
        {:ok, executable}
      else
        failure ->
          {:error,
           {:native_claude_executable_unavailable, native_claude_explanation(failure, host)}}
      end
    end
  end

  # Say what the selection probe found, so onboarding names the actual problem.
  defp native_claude_explanation({:error, %{message: message}}, _host), do: message

  defp native_claude_explanation({:ok, %{"command" => [_node, script]}}, host),
    do:
      "the Claude Code CLI on #{host} is the script #{script}; sign-in needs a native executable"

  defp native_claude_explanation({:ok, {output, status}}, host) when is_integer(status) do
    detail = output |> to_string() |> String.trim()

    "could not check the Claude adapter on #{host} (exit #{status})" <>
      if(detail == "", do: "", else: ": " <> detail)
  end

  defp native_claude_explanation({:error, {:timeout, ms}}, host),
    do: "the Claude adapter check on #{host} did not answer within #{div(ms, 1000)} seconds"

  defp native_claude_explanation(_failure, host),
    do: "could not find a native Claude Code executable on #{host}"

  @doc false
  def finish_native_claude_onboard(config, lease_id, server),
    do: GenServer.call(server, {:finish_native_claude_onboard, config, lease_id}, :infinity)

  @doc false
  def begin_account_onboard(provider, account, server, mode \\ :staged_file),
    do: GenServer.call(server, {:begin_account_onboard, provider, account, mode}, :infinity)

  @doc false
  def account_onboarding_stage(provider, account_id, lease_id, server),
    do: GenServer.call(server, {:account_onboarding_stage, provider, account_id, lease_id})

  @doc """
  Keep the sign-in step the adapter named at begin on the account's lease, so
  finishing the sign-in confirms the login with the same step instead of
  working it out again.
  """
  def keep_account_sign_in(provider, account_id, lease_id, sign_in, server),
    do: GenServer.call(server, {:keep_account_sign_in, provider, account_id, lease_id, sign_in})

  @doc false
  def cancel_account_onboard(provider, account_id, lease_id, server, mode \\ :staged_file),
    do:
      GenServer.call(
        server,
        {:cancel_account_onboard, provider, account_id, lease_id, mode},
        :infinity
      )

  @doc false
  def finish_account_onboard(
        provider,
        account_id,
        lease_id,
        config,
        server,
        mode \\ :staged_file
      ),
      do:
        GenServer.call(
          server,
          {:finish_account_onboard, provider, account_id, lease_id, config, mode},
          :infinity
        )

  @doc "Begin an onboarding lease from the daemon's fixed credential directory."
  @spec begin_daemon_onboard(provider(), GenServer.server()) ::
          {:ok, String.t()} | {:error, term()}
  def begin_daemon_onboard(provider, server \\ __MODULE__),
    do: GenServer.call(server, {:begin_daemon_onboard, provider}, :infinity)

  @doc """
  Install the credential produced in the identified active onboarding lease, as `kind`.

  The kind is stated by the ceremony that produced the credential rather than
  stashed at `begin_onboard/2`, so a lease carries no opinion about what will be
  banked into it. No default arity, deliberately: an omitted kind must fail to
  COMPILE, not silently bank an API key as a subscription.
  """
  @spec finish_onboard(provider(), kind(), String.t(), GenServer.server()) ::
          :ok | {:error, term()}
  def finish_onboard(provider, kind, lease_id, server)
      when kind in [:api_key, :subscription] and is_binary(lease_id),
      do: GenServer.call(server, {:finish_onboard, provider, kind, lease_id}, :infinity)

  @doc "Cancel the identified active onboarding lease without restarting the old credential."
  @spec cancel_onboard(provider(), String.t(), GenServer.server()) :: :ok | {:error, term()}
  def cancel_onboard(provider, lease_id, server \\ __MODULE__),
    do: cancel_onboard(provider, lease_id, nil, server)

  @doc "Cancel an onboarding lease and record a provider-classified failure."
  @spec cancel_onboard(provider(), String.t(), term(), GenServer.server()) ::
          :ok | {:error, term()}
  def cancel_onboard(provider, lease_id, reason, server),
    do: cancel_onboard(provider, lease_id, reason, server, :staged_file)

  @doc false
  def cancel_onboard(provider, lease_id, reason, server, mode),
    do: GenServer.call(server, {:cancel_onboard, provider, lease_id, reason, mode})

  @doc """
  Record confirmed terminal evidence, gate new sessions, and park running sessions.

  Claude's ambiguous `none` status requires an authenticated provider rejection.
  Returns `:ignored` for a live credential and an error for unknown health, with
  no validity change in either case.
  """
  @spec mark_terminal(provider(), term(), GenServer.server()) :: :ok | :ignored | {:error, term()}
  def mark_terminal(provider, evidence, server \\ __MODULE__),
    do: GenServer.call(server, {:mark_terminal, provider, evidence}, :infinity)

  @doc "Classify only pinned terminal evidence. Unknown is always non-terminal."
  @spec terminal_evidence?(provider(), term()) :: boolean()
  def terminal_evidence?(provider, evidence) do
    case Enum.find(Harness.known(), &(&1.credential_provider() == provider)) do
      nil -> false
      module -> module.classify_auth_event(evidence) == :terminal
    end
  end

  @doc """
  Refuse a credential that is present but carries nothing usable.

  A hollow record — keys there, values empty or zero — is the one shape that survives every
  existing check and then fails at the only moment nobody is watching: the next turn, as
  `authentication_failed`, hours later, with no path back to the write that caused it. It
  cost two coder sessions before it was traced. So it is refused HERE, at the write, where
  the file that produced it can still be named.

  The vendor owns the credential inside its harness home and rotates it in place.
  Tightbeam validates onboarding bytes before replacing that one authoritative file.

  A deep check exists only for observed vendor records. Anthropic checks the OAuth shape
  that produced the original incident. OpenCode Go checks Pi's native provider map, which
  was verified with Pi 0.84.1. OpenAI and fixture get the blank check alone, because
  inventing structure a file never had is how this area breaks.

  What decides the deep test is the PRESENCE of the `claudeAiOauth` key, not its type. A
  populated object is inspected field by field; a present but unusable one — `null`, `""`, a
  list, a bare string — is hollow on its face, because the key announces an OAuth record and
  carries nothing to authenticate with. Bytes with no such key are left alone, which is what
  keeps an api key working: it is banked as a BARE STRING under this same filename, so a
  check that assumed JSON would refuse every api_key install.
  """
  @spec refuse_hollow!(provider(), binary(), String.t()) :: :ok
  def refuse_hollow!(provider, bytes, source) do
    case refuse_hollow(provider, bytes, source) do
      :ok -> :ok
      {:error, {:hollow_credential, %{sentence: sentence}}} -> raise sentence
    end
  end

  @doc """
  The same judgement on the ordinary error channel, for callers that have one.

  The onboarding ceremony threads `with :ok <- write_credential!(...)`, and a RAISE there
  does not reach the operator as a refusal -- it kills the `Credentials` GenServer, and the
  caller sees an exit rather than the sentence. Which is the same lesson as the boot path,
  arriving from a different direction: the refusal has to travel by whatever route the
  caller already uses to report failure, or announcing it costs more than the dirt did.
  """
  @spec refuse_hollow(provider(), binary(), String.t()) :: :ok | {:error, term()}
  def refuse_hollow(provider, bytes, source) do
    case hollow(provider, bytes) do
      nil ->
        :ok

      found ->
        provider_name = provider_cli_name(provider)

        sentence =
          "refusing to bank a hollow #{provider_name} credential from #{source}: #{found}. " <>
            "Nothing was banked — the credential on this host is unchanged. A credential " <>
            "with no usable token cannot authenticate a turn, and writing it would report " <>
            "success now and fail every session later. Delete that file and re-run " <>
            "`#{onboard_command(provider)}`."

        {:error, {:hollow_credential, %{source: source, found: found, sentence: sentence}}}
    end
  end

  defp hollow(_provider, bytes) when not is_binary(bytes), do: "it is not readable bytes"

  defp hollow(provider, bytes) do
    if String.trim(bytes) == "" do
      "the credential is empty"
    else
      deep_hollow(provider, bytes)
    end
  end

  # A PRESENT `claudeAiOauth` that is not a usable object is hollow for the same reason an
  # empty token is: the key says "this is an OAuth record" and then carries nothing to
  # authenticate with. Keying on the key's PRESENCE rather than on its type is what closes
  # `null`, `""` and any other non-map value, and it invents no structure -- it is the same
  # field the check already turns on.
  #
  # NOT CLAIMED, deliberately: an UNWRAPPED record (a top-level `accessToken` with no
  # `claudeAiOauth` around it). That is not a shape the vendor writes, and refusing it would
  # assert a credential format nobody has observed.
  defp deep_hollow(:anthropic, bytes) do
    case JSON.decode(bytes) do
      {:ok, %{"claudeAiOauth" => oauth}} when is_map(oauth) ->
        hollow_oauth(oauth)

      {:ok, %{"claudeAiOauth" => _unusable}} ->
        "claudeAiOauth is present but is not an OAuth record"

      _ ->
        nil
    end
  end

  # Recorded from Pi 0.84.1 on 2026-08-23. Pi's native file is a provider map,
  # and `pi auth check --provider opencode-go` accepts this exact API-key shape.
  # A missing or differently typed key cannot authenticate, so refuse it at the
  # write seam rather than banking a file that Pi will later report as absent.
  defp deep_hollow(:local_openai, bytes), do: Providers.hollow_reason(bytes)

  defp deep_hollow(:opencode_go, bytes) do
    case JSON.decode(bytes) do
      {:ok, %{"opencode-go" => %{"type" => "api_key", "key" => key}}}
      when is_binary(key) ->
        if String.trim(key) == "", do: "opencode-go.key is empty", else: nil

      {:ok, %{"opencode-go" => %{"type" => "api_key"}}} ->
        "opencode-go.key is missing or is not text"

      {:ok, %{"opencode-go" => %{"type" => type}}} ->
        "opencode-go.type is #{inspect(type)}; Pi requires api_key"

      {:ok, %{"opencode-go" => _other}} ->
        "opencode-go is present but is not a Pi API-key record"

      {:ok, _other} ->
        "the Pi auth.json has no opencode-go API-key record"

      {:error, error} ->
        "the Pi auth.json is not valid JSON: #{json_error_text(error)}"
    end
  end

  defp deep_hollow(_provider, _bytes), do: nil

  defp provider_cli_name(:opencode_go), do: "opencode-go"
  defp provider_cli_name(:local_openai), do: "local-openai"
  defp provider_cli_name(provider), do: Atom.to_string(provider)

  @doc """
  A recovery hint must name a command the CLI actually accepts. Atom interpolation emits the
  underscore form (`local_openai`), which `tightbeam onboard` rejects, and a bare `--as-user`
  omits the flags a provider requires (`local-openai` needs `--endpoint` and `--name`;
  `opencode-go` needs a credential source). This renders the hyphenated provider name plus the
  provider's required flags with operator-supplied placeholders, so the emitted command parses.
  """
  @spec onboard_command(provider()) :: String.t()
  def onboard_command(provider) when is_atom(provider) do
    required =
      case provider do
        :cursor -> " --api-key"
        :local_openai -> " --endpoint <endpoint-url> --name <provider-name>"
        :opencode_go -> " --api-key"
        _ -> ""
      end

    "tightbeam onboard #{provider_cli_name(provider)}#{required}"
  end

  # Each answer names the FIELD, not just "invalid": the operator reading this has a file in
  # front of them and needs to know which value went missing.
  defp hollow_oauth(oauth) do
    cond do
      blank_token?(Map.get(oauth, "accessToken")) ->
        "claudeAiOauth.accessToken is empty"

      # Present-but-empty only. An OMITTED refresh token is a different record (a setup
      # token has none), and refusing it here would reject credentials that work.
      Map.has_key?(oauth, "refreshToken") and blank_token?(Map.get(oauth, "refreshToken")) ->
        "claudeAiOauth.refreshToken is present but empty, so the credential could never renew"

      match?(expiry when is_integer(expiry) and expiry <= 0, Map.get(oauth, "expiresAt")) ->
        "claudeAiOauth.expiresAt is #{Map.get(oauth, "expiresAt")}, so the credential is born expired"

      true ->
        nil
    end
  end

  defp blank_token?(nil), do: true
  defp blank_token?(token) when is_binary(token), do: String.trim(token) == ""
  defp blank_token?(_other), do: true

  @doc "The exact harness-home credential path for one provider on one machine."
  def credential_path(base_dir, machine, provider, slot \\ "shared") do
    credential_path(Homes.home_path(base_dir, machine, harness_id(provider), slot), provider)
  end

  @doc false
  def credential_path(home, provider), do: Path.join(home, credential_filename(provider))

  @doc false
  def legacy_credential_path(base_dir, provider) when provider in [:openai, :anthropic] do
    Path.join([
      base_dir,
      "auth",
      Atom.to_string(harness_id(provider)),
      credential_filename(provider)
    ])
  end

  @doc false
  def credential_secret_paths(base_dir) do
    base_dir = Path.expand(base_dir)
    active = active_credential_secret_paths(base_dir)
    legacy = legacy_credential_secret_paths(Path.join(base_dir, "auth"))
    Enum.uniq(active ++ legacy)
  end

  defp active_credential_secret_paths(base_dir) do
    case directory_entries(Path.join(base_dir, "homes")) do
      {:ok, machines} ->
        Enum.flat_map(machines, fn machine ->
          machine_dir = Path.join([base_dir, "homes", machine])

          case File.lstat(machine_dir) do
            {:ok, %File.Stat{type: :directory}} ->
              Enum.flat_map(Harness.all(), fn module ->
                harness = module.id()
                provider = module.credential_provider()
                shared = Homes.home_path(base_dir, machine, harness)
                slots = Homes.account_root(base_dir, machine, harness)

                additional =
                  case directory_entries(slots) do
                    {:ok, entries} ->
                      for "acct_" <> _ = slot <- entries, do: Path.join(slots, slot)

                    _ ->
                      []
                  end

                # The adapter names its login files; older homes may hold
                # the provider's original credential file.
                names =
                  Enum.uniq(
                    List.wrap(home_credential_filename(provider)) ++
                      module.account_credential_entries()
                  )

                Enum.flat_map([shared | additional], &credential_paths_in_slot(&1, names))
              end)

            {:ok, %File.Stat{}} ->
              []

            {:error, :enoent} ->
              []

            {:error, reason} ->
              raise_lookup_error(machine_dir, reason)
          end
        end)

      :absent ->
        []

      :not_directory ->
        []
    end
  end

  defp credential_paths_in_slot(home, names) do
    root = Homes.login_home_root(home)

    epochs =
      case directory_entries(root) do
        {:ok, entries} ->
          Enum.flat_map(entries, &credential_in_directory(Path.join(root, &1), names))

        _ ->
          []
      end

    credential_in_directory(home, names) ++ epochs
  end

  defp credential_in_directory(directory, names) do
    case File.lstat(directory) do
      {:ok, %File.Stat{type: :directory}} ->
        Enum.flat_map(names, fn name ->
          path = Path.join(directory, name)

          case File.lstat(path) do
            {:ok, _stat} -> [path]
            {:error, :enoent} -> []
            {:error, reason} -> raise_lookup_error(path, reason)
          end
        end)

      {:ok, %File.Stat{}} ->
        []

      {:error, :enoent} ->
        []

      {:error, reason} ->
        raise_lookup_error(directory, reason)
    end
  end

  defp legacy_credential_secret_paths(auth_dir) do
    case directory_entries(auth_dir) do
      {:ok, _entries} -> legacy_entries(auth_dir)
      :absent -> []
      :not_directory -> []
    end
  end

  defp legacy_entries(directory) do
    case File.ls(directory) do
      {:ok, entries} ->
        Enum.flat_map(entries, fn entry ->
          path = Path.join(directory, entry)

          case File.lstat(path) do
            {:ok, %File.Stat{type: :directory}} -> [path | legacy_entries(path)]
            {:ok, _stat} -> [path]
            {:error, reason} -> raise_lookup_error(path, reason)
          end
        end)

      {:error, reason} ->
        raise_lookup_error(directory, reason)
    end
  end

  defp directory_entries(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :directory}} ->
        case File.ls(path) do
          {:ok, entries} -> {:ok, entries}
          {:error, reason} -> raise_lookup_error(path, reason)
        end

      {:ok, %File.Stat{}} ->
        :not_directory

      {:error, :enoent} ->
        :absent

      {:error, reason} ->
        raise_lookup_error(path, reason)
    end
  end

  defp raise_lookup_error(path, reason) do
    raise File.Error, action: "discover credential bank", path: path, reason: reason
  end

  @impl true
  def init(opts) do
    Tightbeam.DB.owed_work()

    machine = Keyword.fetch!(opts, :machine)

    {:ok,
     %{
       base_dir: Keyword.fetch!(opts, :base_dir),
       credentials_directory: Keyword.get(opts, :credentials_directory),
       staging_base_dir: Keyword.get(opts, :staging_base_dir, Keyword.fetch!(opts, :base_dir)),
       log_event: Keyword.get(opts, :log_event, fn _kind, _subject, _detail -> :ok end),
       machine: machine,
       ssh: Keyword.get(opts, :ssh),
       ssh_bin: Keyword.get(opts, :ssh_bin, System.find_executable("ssh")),
       sh: Keyword.get(opts, :sh, &system_cmd/1),
       status_default_sh: not Keyword.has_key?(opts, :sh),
       sh_out:
         Keyword.get_lazy(opts, :sh_out, fn ->
           if Keyword.has_key?(opts, :sh),
             do: Keyword.fetch!(opts, :sh),
             else: &system_cmd_out/1
         end),
       now: Keyword.get(opts, :now, fn -> System.system_time(:second) end),
       onboarders: Keyword.get(opts, :onboarders, default_onboarders()),
       gate: Keyword.get(opts, :gate, fn _provider -> :ok end),
       stop: Keyword.get(opts, :stop, fn _provider -> :ok end),
       commit_shared_claude_home: Keyword.get(opts, :commit_shared_claude_home),
       park_edge:
         opts
         |> Keyword.get(:park_edge, CommandEdge.request_to(Tightbeam.AdapterCoordinator))
         |> CommandEdge.validate_request!(),
       park_targets: Keyword.get(opts, :park_targets, default_park_targets(machine)),
       park_requests: :gen_server.reqids_new(),
       park_pending: %{},
       park_deferred: %{},
       start: Keyword.get(opts, :start, fn _provider, _kind -> :ok end),
       resume: Keyword.get(opts, :resume, fn _provider -> :ok end),
       on_credential_present: Keyword.get(opts, :on_credential_present, fn _provider -> :ok end),
       on_native_claude_present:
         Keyword.get_lazy(opts, :on_native_claude_present, fn ->
           present = Keyword.get(opts, :on_credential_present, fn _provider -> :ok end)
           fn -> present.(:anthropic) end
         end),
       capture_sessions: Keyword.get(opts, :capture_sessions, fn _provider -> [] end),
       publish_sessions:
         Keyword.get(opts, :publish_sessions, fn _payload, _transition -> :ok end),
       onboarding_lease_ms: Keyword.get(opts, :onboarding_lease_ms, 1_800_000),
       present_but_unverified: %{},
       pending: %{},
       account_pending: %{},
       status_reads: %{},
       rechecks: %{},
       last_status: %{},
       provider_accounts_db: Keyword.get(opts, :provider_accounts_db),
       account_writer_config: Keyword.get(opts, :account_writer_config),
       provider_accounts_registration: Keyword.get(opts, :provider_accounts_registration),
       shared_backfills: %{}
     }, {:continue, :backfill_shared_accounts}}
  end

  @impl true
  def handle_continue(:backfill_shared_accounts, state) do
    {:noreply, Enum.reduce([:openai, :anthropic], state, &start_shared_backfill(&2, &1))}
  end

  @impl true
  def handle_call({:recheck, provider}, from, state) when provider in [:anthropic, :openai] do
    cond do
      Map.has_key?(state.pending, provider) ->
        {:reply, {:error, :in_progress}, state}

      recheck = state.rechecks[provider] ->
        {:noreply, put_in(state.rechecks[provider].waiters, [from | recheck.waiters])}

      true ->
        owner = self()
        ref = make_ref()

        {pid, monitor} =
          spawn_monitor(fn ->
            send(owner, {:recheck_result, provider, ref, perform_recheck(state, provider)})
          end)

        recheck = %{ref: ref, pid: pid, monitor: monitor, waiters: [from]}
        {:noreply, put_in(state.rechecks[provider], recheck)}
    end
  end

  def handle_call({:recheck, _provider}, _from, state),
    do: {:reply, {:error, :unsupported_recheck_provider}, state}

  def handle_call({:status, provider, deadline}, from, state) do
    state = start_shared_backfill(state, provider)

    if System.monotonic_time(:millisecond) >= deadline - @status_cleanup_ms do
      {:reply, unanswered(state, provider), state}
    else
      case expire_status_lease(state, provider, deadline) do
        {:unavailable, :timeout} ->
          {:reply, unanswered(state, provider), state}

        {:unavailable, reason} ->
          {:reply, unavailable(state.machine, provider, reason), state}

        state ->
          if System.monotonic_time(:millisecond) >= deadline - @status_cleanup_ms do
            {:reply, unanswered(state, provider), state}
          else
            owner = self()
            ref = make_ref()
            worker_deadline = deadline - @status_cleanup_ms
            snapshot = state

            pid =
              spawn(fn ->
                result = status_read(snapshot, provider, worker_deadline)
                send(owner, {:status_result, ref, result})
              end)

            monitor = Process.monitor(pid)

            timer =
              Process.send_after(
                self(),
                {:status_deadline, ref},
                max(worker_deadline - System.monotonic_time(:millisecond), 0)
              )

            read = %{
              from: from,
              provider: provider,
              pid: pid,
              monitor: monitor,
              timer: timer,
              deadline: worker_deadline
            }

            {:noreply, put_in(state.status_reads[ref], read)}
          end
      end
    end
  end

  def handle_call({:kind, provider}, _from, state) do
    {:reply, credential_kind(state, provider), state}
  end

  def handle_call({:mark_terminal, provider, evidence}, from, state) do
    confirmation = confirm_terminal_auth(state, provider, evidence)
    state = if confirmation == :terminal, do: cancel_status_reads(state, provider), else: state

    cond do
      confirmation == :ignored ->
        {:reply, :ignored, state}

      confirmation == :not_terminal ->
        {:reply, :ok, state}

      match?({:error, _}, confirmation) ->
        {:reply, confirmation, state}

      pending = state.park_pending[provider] ->
        pending = update_in(pending.waiters, &[from | &1])
        {:noreply, put_in(state.park_pending[provider], pending)}

      true ->
        case read_metadata(state, provider) do
          {:ok, metadata} ->
            first_transition? = metadata["terminal"] != true
            recovery? = metadata["park_pending"] == true

            if first_transition? or recovery? do
              state.gate.(provider)
              captured = capture_sessions(state, provider)

              write_metadata!(
                state,
                provider,
                Map.merge(metadata, %{
                  "provider" => Atom.to_string(provider),
                  "onboarded" => true,
                  "terminal" => true,
                  "last_health" => "revoked",
                  "park_pending" => true
                })
              )

              command = %CredentialPark{
                provider: provider,
                machine: state.machine,
                adapter_keys: Map.fetch!(state.park_targets, provider),
                observed_at: System.system_time(:millisecond)
              }

              {:pending, park_requests} =
                CommandEdge.request(state.park_edge, command, provider, state.park_requests)

              pending = %{waiters: [from], captured: captured}

              {:noreply,
               %{
                 state
                 | park_requests: park_requests,
                   park_pending: Map.put(state.park_pending, provider, pending)
               }}
            else
              {:reply, :ok, state}
            end

          {:error, reason} ->
            {:reply, {:error, reason}, state}
        end
    end
  end

  def handle_call({:onboard, provider} = request, from, %{park_pending: pending} = state)
      when is_map_key(pending, provider) do
    defer_credential_call(provider, request, from, state)
  end

  def handle_call({:onboard, provider}, _from, state) do
    perform_onboard(provider, cancel_status_reads(state, provider))
  end

  def handle_call(
        {:begin_onboard, :anthropic, {:native_cli, _exe}} = request,
        from,
        %{park_pending: pending} = state
      )
      when is_map_key(pending, :anthropic) do
    defer_credential_call(:anthropic, request, from, state)
  end

  def handle_call(
        {:begin_onboard, provider} = request,
        from,
        %{park_pending: pending} = state
      )
      when is_map_key(pending, provider) do
    defer_credential_call(provider, request, from, state)
  end

  def handle_call(
        {:begin_onboard, :anthropic, {:native_cli, _exe}} = request,
        from,
        %{park_pending: pending} = state
      )
      when is_map_key(pending, :anthropic) do
    defer_credential_call(:anthropic, request, from, state)
  end

  def handle_call({:begin_account_onboard, provider, account, :login_home}, _from, state) do
    account_id = account["id"]
    module = Harness.account_module(provider)

    with true <- not is_nil(module),
         %{
           "host" => host,
           "provider" => provider_name,
           "harness" => harness,
           "id" => "acct_" <> _,
           "slot" => slot,
           "kind" => "subscription"
         } <- account,
         true <-
           host == state.machine and provider_name == Atom.to_string(provider) and
             harness == module.wire_name(),
         true <- slot == "shared" or slot == account_id,
         :ok <- state.gate.(provider) do
      state = expire_account_stage(state, account_id)

      if Map.has_key?(state.account_pending, account_id) do
        {:reply, {:error, :account_onboarding_in_progress}, state}
      else
        lease =
          state
          |> prepare_onboarding_lease(provider, slot, {:login_home, module})
          |> Map.merge(%{provider: provider, slot: slot})

        {:reply, onboarding_lease_reply(lease), put_in(state.account_pending[account_id], lease)}
      end
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
      _ -> {:reply, {:error, :account_not_available_for_sign_in}, state}
    end
  end

  def handle_call({:keep_account_sign_in, provider, account_id, lease_id, sign_in}, _from, state) do
    case state.account_pending[account_id] do
      %{id: ^lease_id, provider: ^provider} = lease ->
        {:reply, :ok, put_in(state.account_pending[account_id], Map.put(lease, :sign_in, sign_in))}

      _ ->
        {:reply, {:error, :onboarding_lease_superseded}, state}
    end
  end

  def handle_call({:account_onboarding_stage, provider, account_id, lease_id}, _from, state) do
    state = expire_account_stage(state, account_id)

    case state.account_pending[account_id] do
      %{id: ^lease_id, provider: ^provider} = lease ->
        {:reply, {:ok, lease}, state}

      _ ->
        {:reply, {:error, :onboarding_lease_superseded}, state}
    end
  end

  def handle_call(
        {:cancel_account_onboard, provider, account_id, lease_id, mode},
        _from,
        state
      ) do
    state = expire_account_stage(state, account_id)

    case state.account_pending[account_id] do
      %{id: ^lease_id, provider: ^provider, mode: ^mode, path: path} ->
        :ok = cleanup_staging!(state, path)
        {:reply, :ok, update_in(state.account_pending, &Map.delete(&1, account_id))}

      _ ->
        {:reply, {:error, :onboarding_lease_superseded}, state}
    end
  end

  def handle_call(
        {:finish_account_onboard, provider, account_id, lease_id, config, mode},
        _from,
        state
      ) do
    state = expire_account_stage(state, account_id)

    case state.account_pending[account_id] do
      %{id: ^lease_id, provider: ^provider, mode: :login_home} = lease
      when mode == :login_home ->
        result = commit_login_home(config, state, account_id, lease)

        case result do
          {:ok, _} ->
            {:reply, result, update_in(state.account_pending, &Map.delete(&1, account_id))}

          error ->
            {:reply, error, state}
        end

      _ ->
        {:reply, {:error, :onboarding_lease_superseded}, state}
    end
  end

  def handle_call({:begin_onboard, provider}, _from, state),
    do: begin_shared_onboard(state, provider, :staged_file)

  def handle_call({:begin_onboard, :anthropic, {:native_cli, _exe} = mode}, _from, state),
    do: begin_shared_onboard(state, :anthropic, mode)

  def handle_call(
        {:begin_daemon_onboard, provider} = request,
        from,
        %{park_pending: pending} = state
      )
      when is_map_key(pending, provider) do
    defer_credential_call(provider, request, from, state)
  end

  def handle_call({:begin_daemon_onboard, provider}, _from, state) do
    state = state |> cancel_status_reads(provider) |> expire_lease(provider)
    {previous, pending} = Map.pop(state.pending, provider)
    state = %{state | pending: pending}

    if previous, do: cleanup_staging!(state, previous.path)

    with :ok <- state.gate.(provider),
         :ok <- daemon_credential_supported(state, provider),
         {:ok, bytes} <- read_daemon_credential(state.credentials_directory, provider) do
      path = onboarding_staging_path(state, provider)
      lease_id = Tightbeam.Id.uuid4()
      :ok = prepare_staging!(state, path)
      :ok = File.chmod(path, 0o700)
      :ok = atomic_write!(staged_path(provider, path), bytes)

      lease = %{
        id: lease_id,
        path: path,
        expires_at: state.now.() + div(state.onboarding_lease_ms, 1000)
      }

      {:reply, {:ok, lease_id}, put_in(state.pending[provider], lease)}
    else
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  def handle_call(
        {:finish_native_claude_onboard, _config, _id} = request,
        from,
        %{park_pending: pending} = state
      )
      when is_map_key(pending, :anthropic) do
    defer_credential_call(:anthropic, request, from, state)
  end

  def handle_call({:finish_native_claude_onboard, config, lease_id}, _from, state) do
    state = state |> cancel_status_reads(:anthropic) |> expire_lease(:anthropic)

    case state.pending[:anthropic] do
      %{id: ^lease_id, mode: :native_cli} = lease ->
        case commit_native_shared(config, state, lease) do
          :ok ->
            state = update_in(state.pending, &Map.delete(&1, :anthropic))

            result =
              with :ok <- state.on_native_claude_present.(),
                   captured <- capture_sessions(state, :anthropic),
                   :ok <- state.resume.(:anthropic) do
                send(self(), {:backfill_shared_account, :anthropic})
                publish_sessions(state, captured, :onboarded)
                :ok
              end

            {:reply, result, update_in(state.present_but_unverified, &Map.delete(&1, :anthropic))}

          {:error, _} = error ->
            {:reply, error, state}
        end

      _ ->
        {:reply, {:error, :onboarding_lease_superseded}, state}
    end
  end

  def handle_call(
        {:finish_onboard, provider, _kind, _lease_id} = request,
        from,
        %{park_pending: pending} = state
      )
      when is_map_key(pending, provider) do
    defer_credential_call(provider, request, from, state)
  end

  def handle_call({:finish_onboard, provider, kind, lease_id}, _from, state) do
    state = state |> cancel_status_reads(provider) |> expire_lease(provider)

    case Map.fetch(state.pending, provider) do
      {:ok, %{id: ^lease_id, mode: :native_cli}} ->
        {:reply, {:error, :native_login_finish_required}, state}

      {:ok, %{id: ^lease_id, path: path}} ->
        {result, state} = finish_staged_onboard(state, provider, kind, path)

        if result == {:error, :unconfirmed_writer_settlement} do
          {:reply, result, state}
        else
          cleanup_staging!(state, path)
          {:reply, result, update_in(state.pending, &Map.delete(&1, provider))}
        end

      _missing_or_superseded ->
        {:reply, {:error, :onboarding_lease_superseded}, state}
    end
  end

  def handle_call(
        {:cancel_onboard, provider, _lease_id, _reason, _mode} = request,
        from,
        %{park_pending: pending} = state
      )
      when is_map_key(pending, provider) do
    defer_credential_call(provider, request, from, state)
  end

  def handle_call({:cancel_onboard, provider, lease_id, reason, mode}, _from, state) do
    state = cancel_status_reads(state, provider)

    case Map.fetch(state.pending, provider) do
      {:ok, %{id: ^lease_id, path: path} = lease} ->
        if Map.get(lease, :mode, :staged_file) == mode do
          cleanup_staging!(state, path)
          if mode != :native_cli, do: record_onboarding_failure!(state, provider, reason)
          {:reply, :ok, update_in(state.pending, &Map.delete(&1, provider))}
        else
          {:reply, {:error, :onboarding_lease_superseded}, state}
        end

      _missing_or_superseded ->
        {:reply, {:error, :onboarding_lease_superseded}, state}
    end
  end

  # Claude ACP can report `none` when subscriptionType is absent. A subscription
  # becomes terminal on authenticated turn evidence. Running auth status here
  # could refresh the same login while its adapter is still running.
  # The API-key probe stays under the credential owner until confirmation.
  defp confirm_terminal_auth(state, :anthropic, %{"authStatus" => %{"kind" => "none"}}) do
    home =
      resolved_home(
        state.account_writer_config || %{},
        credential_target(state),
        :claude,
        "shared"
      )

    case credential_kind(state, :anthropic) do
      kind when kind in [:subscription, :api_key] ->
        case Tightbeam.Harness.Claude.credential_live?(credential_target(state), home,
               credential_kind: kind,
               transport: &Tightbeam.Harness.Support.credential_transport/2
             ) do
          {:dead, _reason} -> :terminal
          :live -> :ignored
          {:unknown, reason} -> {:error, {:auth_status_unconfirmed, reason}}
        end

      reason ->
        {:error, {:auth_status_unconfirmed, reason}}
    end
  end

  defp confirm_terminal_auth(_state, provider, evidence) do
    if terminal_evidence?(provider, evidence), do: :terminal, else: :not_terminal
  end

  @impl true
  def handle_info({:backfill_shared_account, provider}, state),
    do: {:noreply, start_shared_backfill(state, provider)}

  def handle_info({:shared_backfill_finished, provider}, state),
    do: {:noreply, update_in(state.shared_backfills, &Map.delete(&1, provider))}

  def handle_info({:recheck_result, provider, ref, result}, state) do
    case state.rechecks[provider] do
      %{ref: ^ref} = recheck ->
        Process.demonitor(recheck.monitor, [:flush])
        state = update_in(state.rechecks, &Map.delete(&1, provider))
        {reply, state} = finish_recheck(state, provider, result)
        Enum.each(recheck.waiters, &GenServer.reply(&1, reply))
        {:noreply, state}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:status_result, ref, result}, state) do
    case Map.pop(state.status_reads, ref) do
      {nil, _reads} ->
        {:noreply, state}

      {read, reads} ->
        Process.cancel_timer(read.timer)
        Process.demonitor(read.monitor, [:flush])

        answer =
          if System.monotonic_time(:millisecond) < read.deadline and
               not match?({:unavailable, %{reason: :timeout}}, result),
             do: result,
             else: unanswered(state, read.provider)

        GenServer.reply(read.from, answer)
        state = %{state | status_reads: reads}

        state =
          if match?(:onboarded, answer) or match?({:needs_onboarding, _}, answer),
            do: put_in(state.last_status[read.provider], answer),
            else: state

        {:noreply, state}
    end
  end

  def handle_info({:status_deadline, ref}, state) do
    case Map.pop(state.status_reads, ref) do
      {nil, _reads} ->
        {:noreply, state}

      {read, reads} ->
        cancel_status_worker(read.pid)
        Process.demonitor(read.monitor, [:flush])
        GenServer.reply(read.from, unanswered(state, read.provider))
        {:noreply, %{state | status_reads: reads}}
    end
  end

  def handle_info({:DOWN, monitor, :process, _pid, reason} = message, state) do
    case Enum.find(state.status_reads, fn {_ref, read} -> read.monitor == monitor end) do
      nil ->
        handle_recheck_down(monitor, reason, message, state)

      {ref, read} ->
        Process.cancel_timer(read.timer)

        GenServer.reply(
          read.from,
          unavailable(state.machine, read.provider, {:probe_failed, reason})
        )

        {:noreply, update_in(state.status_reads, &Map.delete(&1, ref))}
    end
  end

  @impl true
  def handle_info(message, state) when map_size(state.park_pending) > 0 do
    handle_park_info(message, state)
  end

  defp handle_recheck_down(monitor, reason, message, state) do
    case Enum.find(state.rechecks, fn {_provider, recheck} -> recheck.monitor == monitor end) do
      nil ->
        handle_park_info(message, state)

      {provider, recheck} ->
        error =
          {:error,
           {:credential_verification_unavailable,
            {:worker_failed, ErrorDiagnostic.redact_text(inspect(reason))}}}

        Enum.each(recheck.waiters, &GenServer.reply(&1, error))
        {:noreply, update_in(state.rechecks, &Map.delete(&1, provider))}
    end
  end

  defp perform_recheck(state, provider) do
    case read_effective_metadata(state, provider) do
      {:ok, metadata} ->
        if credential_record_present?(state, provider, metadata) do
          {metadata, start_for_finish(state, provider, decode_kind(metadata["kind"]))}
        else
          {:error, :missing}
        end

      error ->
        error
    end
  end

  defp finish_recheck(state, provider, {metadata, :ok}) when is_map(metadata) do
    verified =
      metadata
      |> Map.delete("present_but_unverified")
      |> Map.merge(%{"onboarded" => true, "terminal" => false, "last_health" => "onboarded"})

    case write_metadata_result(state, provider, verified) do
      :ok ->
        state = cancel_status_reads(state, provider)
        finish_activation_notifications(state, provider)

      error ->
        {error, state}
    end
  end

  defp finish_recheck(state, provider, {metadata, failure}) when is_map(metadata) do
    cause = %{"recheck" => ErrorDiagnostic.redact_text(inspect(failure))}

    failed =
      Map.merge(metadata, %{
        "onboarded" => false,
        "last_health" => "present_but_unverified",
        "present_but_unverified" => cause
      })

    marker = write_metadata_result(state, provider, failed)
    state = put_in(state.present_but_unverified[provider], cause)
    {if(marker == :ok, do: failure, else: marker), state}
  end

  defp finish_recheck(state, _provider, error), do: {error, state}

  defp handle_park_info(message, state) when map_size(state.park_pending) > 0 do
    case CommandEdge.check_response(message, state.park_requests) do
      {:answered, provider, result, park_requests} ->
        finish_park(provider, result, %{state | park_requests: park_requests})

      {:failed, provider, reason, park_requests} ->
        finish_park(provider, {:error, {:park_request_failed, reason}}, %{
          state
          | park_requests: park_requests
        })

      :no_request ->
        {:noreply, state}

      :no_reply ->
        {:noreply, state}
    end
  end

  defp handle_park_info(_message, state), do: {:noreply, state}

  defp status_read(state, provider, deadline) do
    if state.ssh != nil and (not is_binary(state.ssh_bin) or state.ssh_bin == "") do
      unavailable(state.machine, provider, :ssh_unavailable)
    else
      sh = state.sh

      state =
        %{
          state
          | sh: fn argv ->
              result =
                if state.status_default_sh,
                  do: status_command(argv, deadline, state.ssh_bin),
                  else: sh.(argv)

              case result do
                {_output, 255} -> throw({:status_transport, 255})
                other -> other
              end
            end
        }

      try do
        credential_status(Map.put(state, :status_direct_remote_run, true), provider)
      rescue
        error ->
          log_status_failure("credential status probe", :error, error)
          unavailable(state.machine, provider, :probe_failed)
      catch
        {:status_transport, code} ->
          unavailable(state.machine, provider, {:transport, code})

        :status_timeout ->
          unavailable(state.machine, provider, :timeout)

        :status_executable_unavailable ->
          unavailable(state.machine, provider, :command_unavailable)

        kind, reason ->
          log_status_failure("credential status probe", kind, reason)
          unavailable(state.machine, provider, :probe_failed)
      end
    end
  end

  defp status_command([binary | args], deadline, ssh_bin) do
    executable =
      if binary == "ssh" and is_binary(ssh_bin),
        do: ssh_bin,
        else: System.find_executable(binary)

    if not is_binary(executable), do: throw(:status_executable_unavailable)

    port =
      Port.open(
        {:spawn_executable, executable},
        [:binary, :exit_status, :stderr_to_stdout, args: args]
      )

    try do
      status_command_result(port, deadline, [])
    catch
      kind, reason ->
        kill_status_port(port)
        :erlang.raise(kind, reason, __STACKTRACE__)
    after
      if Port.info(port) != nil, do: Port.close(port)
    end
  end

  defp kill_status_port(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, pid} ->
        _ = System.cmd("/bin/kill", ["-KILL", Integer.to_string(pid)], stderr_to_stdout: true)
        :ok

      _ ->
        :ok
    end
  end

  defp status_command_result(port, deadline, output) do
    remaining = deadline - System.monotonic_time(:millisecond)
    if remaining <= 0, do: throw(:status_timeout)

    receive do
      {^port, {:data, bytes}} ->
        status_command_result(port, deadline, [bytes | output])

      {^port, {:exit_status, code}} ->
        {output |> Enum.reverse() |> IO.iodata_to_binary(), code}

      :cancel_status ->
        throw(:status_cancelled)
    after
      remaining -> throw(:status_timeout)
    end
  end

  defp perform_onboard(_provider, %{ssh: destination} = state) when is_binary(destination) do
    {:reply, {:error, :interactive_onboarding_required_on_machine}, state}
  end

  defp perform_onboard(provider, state) do
    {result, state} =
      with :ok <- state.gate.(provider),
           :ok <- state.stop.(provider),
           {:ok, credential} <- Map.fetch!(state.onboarders, provider).(state),
           :ok <- prepare_staged_activation(state, provider, :subscription),
           :ok <- write_credential!(state, provider, credential) do
        case state.start.(provider, :subscription) do
          :ok ->
            result =
              with :ok <- mark_onboarded!(state, provider, :subscription, credential),
                   :ok <- notify_credential_present(state, provider),
                   captured <- capture_sessions(state, provider),
                   :ok <- state.resume.(provider) do
                publish_sessions(state, captured, :onboarded)
                :ok
              end

            {result, update_in(state.present_but_unverified, &Map.delete(&1, provider))}

          failure ->
            failed_finish(state, provider, :subscription, failure)
        end
      else
        {:error, {:unsupported, :no_subscription}} = error ->
          write_metadata!(state, provider, %{
            "provider" => Atom.to_string(provider),
            "onboarded" => false,
            "terminal" => false,
            "subscription_status" => "unsupported",
            "last_health" => "no_subscription"
          })

          {error, state}

        {:error, _reason} = error ->
          {error, state}
      end

    {:reply, result, state}
  end

  defp capture_sessions(state, provider) do
    try do
      state.capture_sessions.(provider)
    rescue
      error ->
        log_status_failure("credential session capture", :error, error)
        []
    catch
      kind, reason ->
        log_status_failure("credential session capture", kind, reason)
        []
    end
  end

  defp finish_park(provider, result, state) do
    state = cancel_status_reads(state, provider)
    pending = Map.fetch!(state.park_pending, provider)

    result =
      if result == :ok do
        case read_metadata(state, provider) do
          {:ok, metadata} ->
            write_metadata!(state, provider, Map.put(metadata, "park_pending", false))
            publish_sessions(state, pending.captured, :terminal)
            :ok

          {:error, reason} ->
            {:error, reason}
        end
      else
        result
      end

    if result != :ok do
      state.log_event.(
        "credential_park_unconfirmed",
        "#{provider}@#{state.machine}",
        inspect(result)
      )
    end

    Enum.each(pending.waiters, &GenServer.reply(&1, result))

    state = update_in(state.park_pending, &Map.delete(&1, provider))
    {:noreply, resume_credential_calls(provider, state)}
  end

  defp defer_credential_call(provider, request, from, state) do
    deferred =
      Map.update(state.park_deferred, provider, [{request, from}], &[{request, from} | &1])

    {:noreply, %{state | park_deferred: deferred}}
  end

  defp resume_credential_calls(provider, state) do
    {deferred, park_deferred} = Map.pop(state.park_deferred, provider, [])
    state = %{state | park_deferred: park_deferred}

    deferred
    |> Enum.reverse()
    |> Enum.reduce(state, fn {request, from}, state ->
      case handle_call(request, from, state) do
        {:reply, reply, state} ->
          GenServer.reply(from, reply)
          state

        {:noreply, state} ->
          state
      end
    end)
  end

  defp publish_sessions(state, captured, transition) do
    try do
      state.publish_sessions.(captured, transition)
    rescue
      error ->
        log_status_failure("credential session publication", :error, error)
        :ok
    catch
      kind, reason ->
        log_status_failure("credential session publication", kind, reason)
        :ok
    end
  end

  # Fixed operation name and a safe class only; never provider output, paths or
  # credential bytes.
  defp log_status_failure(operation, kind, reason) do
    Logger.warning("#{operation} failed (#{ErrorDiagnostic.log_summary(kind, reason)})")
  end

  # Leases expire at the READ seams only — no timer, no sweep, matching this
  # module's stated posture ("expiry is compared only at read seams"). An expired
  # lease is not a new state: it runs the cancel path, so a provider wedged by a
  # CLI that died between `begin` and `cancel` heals into exactly the condition an
  # explicit cancel would have left, without a gateway restart. It does NOT write
  # provider health — `record_onboarding_failure!` no-ops for `:lease_expired` —
  # because a timeout observed nothing about the credential; recording one as a
  # verdict would be a failure stored as a plausible fact.
  defp expire_account_stage(state, account_id) do
    now = state.now.()

    case state.account_pending[account_id] do
      %{expires_at: expires_at, path: path} when expires_at <= now ->
        :ok = cleanup_staging!(state, path)
        update_in(state.account_pending, &Map.delete(&1, account_id))

      _ ->
        state
    end
  end

  defp expire_lease(state, provider) do
    with {:ok, %{path: path, expires_at: expires_at}} <- Map.fetch(state.pending, provider),
         true <- expires_at <= state.now.() do
      cleanup_staging!(state, path)
      record_onboarding_failure!(state, provider, :lease_expired)
      state.log_event.("credential_lease_expired", "#{provider}@#{state.machine}", nil)
      update_in(state.pending, &Map.delete(&1, provider))
    else
      _ -> state
    end
  end

  defp expired_lease?(state, provider) do
    case Map.get(state.pending, provider) do
      %{expires_at: expires_at} -> expires_at <= state.now.()
      _ -> false
    end
  end

  defp expire_status_lease(state, provider, deadline) do
    if expired_lease?(state, provider) do
      state = cancel_status_reads(state, provider)

      if state.ssh == nil do
        expire_lease(state, provider)
      else
        sh = state.sh

        bounded = %{
          state
          | sh: fn argv ->
              result =
                if state.status_default_sh,
                  do: status_command(argv, deadline - @status_cleanup_ms, state.ssh_bin),
                  else: sh.(argv)

              case result do
                {_output, 255} -> throw({:status_transport, 255})
                other -> other
              end
            end
        }

        try do
          %{expire_lease(bounded, provider) | sh: sh}
        rescue
          error ->
            log_status_failure("credential status lease cleanup", :error, error)
            {:unavailable, :lease_cleanup_failed}
        catch
          {:status_transport, code} ->
            {:unavailable, {:transport, code}}

          :status_timeout ->
            {:unavailable, :timeout}

          :status_executable_unavailable ->
            {:unavailable, :command_unavailable}

          kind, reason ->
            log_status_failure("credential status lease cleanup", kind, reason)
            {:unavailable, :lease_cleanup_failed}
        end
      end
    else
      state
    end
  end

  defp cancel_status_reads(state, provider) do
    state = cancel_recheck(state, provider)

    reads =
      Enum.reduce(state.status_reads, %{}, fn {ref, read}, remaining ->
        if read.provider == provider do
          Process.cancel_timer(read.timer)
          cancel_status_worker(read.pid)
          Process.demonitor(read.monitor, [:flush])

          GenServer.reply(
            read.from,
            unavailable(state.machine, read.provider, :lifecycle_changed)
          )

          remaining
        else
          Map.put(remaining, ref, read)
        end
      end)

    %{state | status_reads: reads, last_status: Map.delete(state.last_status, provider)}
  end

  defp cancel_recheck(state, provider) do
    case Map.pop(state.rechecks, provider) do
      {nil, _} ->
        state

      {recheck, remaining} ->
        Process.demonitor(recheck.monitor, [:flush])
        Process.exit(recheck.pid, :kill)
        Enum.each(recheck.waiters, &GenServer.reply(&1, {:error, :lifecycle_changed}))
        %{state | rechecks: remaining}
    end
  end

  defp cancel_status_worker(pid) do
    send(pid, :cancel_status)
    {:ok, _timer} = :timer.apply_after(250, Process, :exit, [pid, :kill])
  end

  defp record_onboarding_failure!(state, provider, :unsupported_no_subscription) do
    write_metadata!(state, provider, %{
      "provider" => Atom.to_string(provider),
      "onboarded" => false,
      "terminal" => false,
      "subscription_status" => "unsupported",
      "last_health" => "no_subscription"
    })
  end

  defp record_onboarding_failure!(_state, _provider, _reason), do: :ok

  defp credential_status(state, provider) do
    cond do
      cause = state.present_but_unverified[provider] ->
        {:needs_onboarding, {:present_but_unverified, cause}}

      Map.has_key?(state.pending, provider) ->
        {:needs_onboarding, :in_progress}

      true ->
        credential_status_from_metadata(state, provider)
    end
  end

  defp credential_status_from_metadata(state, provider) do
    case read_effective_metadata(state, provider) do
      {:ok, metadata} ->
        cond do
          cause = metadata["present_but_unverified"] ->
            {:needs_onboarding, {:present_but_unverified, cause}}

          metadata["subscription_status"] == "unsupported" ->
            {:needs_onboarding, {:unsupported, :no_subscription}}

          metadata["terminal"] == true ->
            {:needs_onboarding, :revoked}

          credential_record_present?(state, provider, metadata) ->
            :onboarded

          true ->
            {:needs_onboarding, :missing}
        end

      {:error, reason} ->
        {:needs_onboarding, reason}
    end
  end

  defp notify_credential_present(state, provider) do
    with :ok <- state.on_credential_present.(provider) do
      send(self(), {:backfill_shared_account, provider})
      :ok
    end
  end

  defp start_shared_backfill(%{provider_accounts_db: nil} = state, _provider), do: state

  defp start_shared_backfill(state, provider) when provider in [:openai, :anthropic] do
    if Map.has_key?(state.shared_backfills, provider) do
      state
    else
      owner = self()

      {:ok, pid} =
        Task.start_link(fn ->
          try do
            backfill_shared_account(state.provider_accounts_db, state, provider)
          rescue
            error -> log_shared_backfill_error(state, provider, Exception.message(error))
          catch
            :exit, reason -> log_shared_backfill_error(state, provider, inspect(reason))
          after
            send(owner, {:shared_backfill_finished, provider})
          end
        end)

      put_in(state.shared_backfills[provider], pid)
    end
  end

  defp start_shared_backfill(state, _provider), do: state

  defp backfill_shared_account(db, state, provider) do
    harness = harness_id(provider)
    home = Homes.home_path(state.base_dir, state.machine, harness)
    module = Harness.module!(harness)

    if is_nil(Tightbeam.ProviderAccounts.shared_id(db, harness, state.machine)) do
      file_ready? = module.credential_ready?(credential_target(state), home)

      with true <- file_ready? or provider == :anthropic,
           {:ok, metadata} <- read_metadata(state, provider),
           true <-
             file_ready? or
               native_claude_login?(state.base_dir, state.machine, provider, metadata) do
        {login_state, reason} = backfill_login_state(metadata)

        Tightbeam.ProviderAccounts.record_existing_shared(
          db,
          state.machine,
          provider,
          harness,
          decode_kind(metadata["kind"]),
          login_state,
          reason,
          metadata["onboarded_at_ms"],
          state.provider_accounts_registration
        )
      end
      |> case do
        false -> :ok
        {:ok, :ok} -> :ok
        {:error, reason} -> log_shared_backfill_error(state, provider, inspect(reason))
      end
    end
  end

  defp log_shared_backfill_error(state, provider, reason) do
    Logger.warning(
      "provider account backfill refused for #{provider}@#{state.machine}: #{reason}"
    )
  end

  defp backfill_login_state(metadata) do
    cond do
      metadata["present_but_unverified"] -> {"needs_sign_in", "never_verified"}
      metadata["subscription_status"] == "unsupported" -> {"needs_sign_in", "unreadable"}
      metadata["terminal"] == true -> {"needs_sign_in", "rejected_by_provider"}
      true -> {"signed_in", "ok"}
    end
  end

  defp credential_kind(state, provider) do
    case read_effective_metadata(state, provider) do
      {:ok, metadata} ->
        if credential_record_present?(state, provider, metadata) do
          decode_kind(metadata["kind"])
        else
          :none
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp read_effective_metadata(%{provider_accounts_db: db} = state, :anthropic)
       when not is_nil(db) do
    alias Tightbeam.ProviderAccounts

    slot = Homes.home_path(state.base_dir, state.machine, :claude)
    pointer = ProviderAccounts.committed_home(db, state.machine, :claude, "shared")

    if verified_login_home(pointer, slot) == slot do
      read_metadata(state, :anthropic)
    else
      account = ProviderAccounts.get(db, ProviderAccounts.shared_id(db, :claude, state.machine))

      effective = %{
        "kind" => account["kind"],
        "terminal" => account["loginReason"] == "rejected_by_provider",
        "onboarded_at_ms" => account["signedInAt"],
        "nativeHome" => %{"epoch" => pointer.epoch, "path" => pointer.path}
      }

      # A recheck belongs to this home epoch. A marker from an older login
      # must not taint a newly committed home, nor disappear after a restart.
      native_home = effective["nativeHome"]

      case read_metadata(state, :anthropic) do
        {:ok, %{"nativeHome" => ^native_home} = metadata} ->
          {:ok, Map.merge(Map.take(metadata, ["present_but_unverified"]), effective)}

        {:ok, _} ->
          {:ok, effective}

        error ->
          error
      end
    end
  end

  defp read_effective_metadata(state, provider), do: read_metadata(state, provider)

  defp credential_record_present?(state, provider, metadata) do
    native_claude_login?(state.base_dir, state.machine, provider, metadata) or
      credential_present?(state, provider)
  end

  defp native_claude_login?(base_dir, machine, :anthropic, %{"kind" => "subscription"} = metadata) do
    slot = Homes.home_path(base_dir, machine, :claude)
    verified_login_home(metadata_claude_home(metadata), slot) != slot
  end

  defp native_claude_login?(_base_dir, _machine, _provider, _metadata), do: false

  # Every credential banked before this invariant existed is a subscription BY
  # CONSTRUCTION—there was no other onboarding path—so metadata without a "kind"
  # reads as one. That is a migration default over OUR OWN recorded metadata, not
  # an inference from the credential file, which nothing here does.
  defp decode_kind("api_key"), do: :api_key
  defp decode_kind(_recorded), do: :subscription

  defp credential_present?(state, :local_openai) do
    case Providers.read_all_target(credential_target(state)) do
      {:ok, [_ | _]} -> true
      _ -> false
    end
  end

  defp credential_present?(state, provider) do
    target = credential_target(state)

    provider
    |> harnesses_for_provider()
    |> Enum.any?(fn module ->
      module.credential_ready?(
        target,
        Homes.home_path(state.base_dir, state.machine, module.id())
      )
    end)
  end

  # The hollow check returns rather than raises here: both callers thread
  # `with :ok <- write_credential!(...)`, so an error tuple reaches the operator as the
  # refusal it is, while a raise would kill this GenServer and surface as an exit.
  defp write_credential!(state, :openai, credential) do
    with :ok <- refuse_hollow(:openai, credential.bytes, "the onboarding ceremony") do
      atomic_write!(credential_home_path(state, :openai), credential.bytes)
      reconcile_provider_homes(state, :openai)
      :ok
    end
  end

  defp write_credential!(state, :anthropic, credential) do
    with :ok <- refuse_hollow(:anthropic, credential.bytes, "the onboarding ceremony") do
      atomic_write!(
        credential_home_path(state, :anthropic),
        String.trim(credential.bytes) <> "\n"
      )

      reconcile_provider_homes(state, :anthropic)
      :ok
    end
  end

  # Cursor holds ONE kind, an API key, and it never lands in a harness home: the
  # cursor CLI reads no credential file, only the CURSOR_API_KEY env var, so the
  # banked key is injected at spawn by the cursor harness rather than linked in.
  # It is banked as a bare string, trimmed, exactly as an anthropic API key is —
  # the blank check is all refuse_hollow can say about a bare secret, and the deep
  # anthropic check does not apply.
  defp write_credential!(state, :cursor, credential) do
    with :ok <- refuse_hollow(:cursor, credential.bytes, "the onboarding ceremony") do
      atomic_write!(
        credential_store_path(state, :cursor),
        String.trim(credential.bytes) <> "\n",
        bank_dir_mode(:cursor)
      )

      seed_cursor_preferences!(state)
      reconcile_provider_homes(state, :cursor)
      :ok
    end
  end

  defp write_credential!(state, :opencode_go, credential) do
    with :ok <- refuse_hollow(:opencode_go, credential.bytes, "the onboarding ceremony") do
      atomic_write!(credential_home_path(state, :opencode_go), credential.bytes)
      reconcile_provider_homes(state, :opencode_go)
      :ok
    end
  end

  defp write_credential!(state, :local_openai, credential) do
    with :ok <- refuse_hollow(:local_openai, credential.bytes, "the onboarding ceremony"),
         {:ok, name} <- provider_name_from_bytes(credential.bytes) do
      path = Providers.provider_path(state.base_dir, name)
      File.mkdir_p!(Providers.providers_dir(state.base_dir))
      atomic_write!(path, credential.bytes)
      reconcile_provider_homes(state, :local_openai)
      :ok
    end
  end

  defp write_credential!(state, :fixture_provider, credential) do
    with :ok <- refuse_hollow(:fixture_provider, credential.bytes, "the onboarding ceremony") do
      atomic_write!(credential_home_path(state, :fixture_provider), credential.bytes)
      reconcile_provider_homes(state, :fixture_provider)
      :ok
    end
  end

  # Cursor's pinned loader merges defaults into this version-only seed, validates
  # the completed document, and replaces the file atomically. Seed the non-secret
  # canonical document before home reconciliation and the planned stop/start
  # below. Reconciliation projects a read-only copy; the fresh Cursor process can
  # then replace it inside the group-writable home with its own writable runtime
  # copy. An existing canonical preference file is operator state and remains
  # untouched.
  defp seed_cursor_preferences!(state) do
    path = Path.join(Path.dirname(credential_store_path(state, :cursor)), "cli-config.json")

    case :file.open(path, [:write, :exclusive, :binary]) do
      {:ok, io} ->
        :ok = :file.write(io, Tightbeam.Harness.Cursor.initial_cli_config())
        :ok = :file.close(io)
        File.chmod!(path, 0o600)

      {:error, :eexist} ->
        :ok

      {:error, reason} ->
        raise File.Error, reason: reason, action: "seed Cursor preferences", path: path
    end
  end

  defp reconcile_provider_homes(state, provider) do
    target = credential_target(state)

    Enum.each(harnesses_for_provider(provider), fn module ->
      home = Homes.home_path(state.base_dir, state.machine, module.id())

      desired = %{
        harness: module.id(),
        machine: state.machine,
        rails: Rails.hook_settings(module.id()),
        credential_home: home
      }

      desired =
        case module.id() do
          :cursor -> Map.put(desired, :auth_dir, store_dir(state.base_dir, :cursor))
          :pi -> Map.put(desired, :auth_dir, home)
          _ -> desired
        end

      module.reconcile_home(
        target,
        home,
        desired
      )
    end)
  end

  defp credential_target(state),
    do: %{
      base_dir: state.staging_base_dir,
      host_config: %{ssh: state.ssh, base_dir: state.base_dir},
      host_name: state.machine,
      sh: state.sh,
      sh_out: state.sh_out,
      status_direct_remote_run: Map.get(state, :status_direct_remote_run, false),
      find_executable: fn
        "ssh" -> state.ssh_bin
        name -> System.find_executable(name)
      end
    }

  # No anthropic entry: the subscription ceremony lives in the Rust CLI
  # (`ceremonies.rs`), which is what an operator actually runs and the only copy
  # that reads the token off a replayed screen and validates it before banking.
  defp default_onboarders do
    onboarders = %{
      openai: &onboard_openai/1
    }

    if @fixture_provider? do
      Map.put(onboarders, :fixture_provider, fn _state ->
        {:ok, %{bytes: "fixture-provider-credential", expires_at: nil}}
      end)
    else
      onboarders
    end
  end

  defp harnesses_for_provider(:local_openai), do: [Tightbeam.Harness.Pi]

  defp harnesses_for_provider(provider),
    do: Enum.filter(Harness.known(), &(&1.credential_provider() == provider))

  defp default_park_targets(machine) do
    Harness.all()
    |> Enum.group_by(& &1.credential_provider(), &{&1.id(), "shared", machine})
  end

  defp commit_login_home(config, state, id, %{slot: slot, module: module} = lease) do
    alias Tightbeam.ProviderAccounts

    db = state.provider_accounts_db
    harness = module.wire_name()

    with %{"host" => host, "slot" => ^slot, "harness" => ^harness, "loginState" => login_state} =
           account
         when host == state.machine and login_state != "removed" <-
           ProviderAccounts.get(db, id),
         {:ok, target} <- Tightbeam.Placement.account_target(config, state.machine),
         {:ok, signed_in} <-
           complete_sign_in(module, target, lease.path, account_sign_in_opts(config, state, lease)),
         {:ok, identity} <- ProviderAccounts.check_sign_in_identity(db, account, signed_in),
         :ok <-
           commit_managed_home(config, state, module, slot, fn ->
             mark_login_home_signed_in(db, id, identity, lease)
           end) do
      event =
        if is_binary(account["identityKey"]) and
             account["identityKey"] == signed_in["identityKey"],
           do: :resigned_same_identity,
           else: :signed_in

      notify_account_capacity(config, id, event)
      {:ok, %{identity_unverified: identity["identityUnverified"] == true}}
    else
      {:error, _} = error -> error
      _ -> {:error, :account_not_available_for_sign_in}
    end
  end

  defp complete_sign_in(module, target, home, opts) do
    case module.account_complete_sign_in(target, home, opts) do
      {:ok, identity} when is_map(identity) -> {:ok, identity}
      {:error, _} = error -> error
      _ -> {:error, :account_sign_in_not_ready}
    end
  end

  defp account_sign_in_opts(config, state, lease) do
    case lease do
      %{sign_in: sign_in} when is_map(sign_in) -> sign_in_opts(config, state) ++ [sign_in: sign_in]
      _ -> sign_in_opts(config, state)
    end
  end

  defp sign_in_opts(config, state) do
    [
      path_prefix: native_claude_path_prefix(config, state.machine),
      sh_out: state.sh_out,
      config: config
    ]
  end

  defp commit_native_shared(config, state, lease) do
    with {:ok, signed_in} <- native_claude_ready(config, state, lease) do
      if Map.get(config, :provider_accounts_enabled, false) do
        db = Map.get(config, :db, Tightbeam.DB)

        commit_managed_home(config, state, Harness.Claude, "shared", fn ->
          with {:ok, account} <- native_shared_account(db, state),
               {:ok, identity} <-
                 Tightbeam.ProviderAccounts.check_sign_in_identity(db, account, signed_in) do
            mark_login_home_signed_in(db, account["id"], identity, lease)
          end
        end)
      else
        commit = fn ->
          write_metadata_result(state, :anthropic, %{
            "provider" => "anthropic",
            "kind" => "subscription",
            "onboarded" => true,
            "terminal" => false,
            "last_health" => "onboarded",
            "onboarded_at_ms" => System.system_time(:millisecond),
            "nativeHome" => %{"epoch" => lease.id, "path" => lease.path}
          })
        end

        case state.commit_shared_claude_home do
          nil ->
            with :ok <- stop_for_finish(state, :anthropic), do: commit.()

          commit_under_custody ->
            commit_under_custody.({:claude, "shared", state.machine}, commit)
        end
      end
    end
  end

  defp native_shared_account(db, state) do
    alias Tightbeam.ProviderAccounts

    case ProviderAccounts.for_slot(db, state.machine, :claude, "shared") do
      nil ->
        with {:ok, :ok} <-
               ProviderAccounts.record_existing_shared(
                 db,
                 state.machine,
                 :anthropic,
                 :claude,
                 :subscription,
                 "needs_sign_in",
                 "never_verified",
                 nil,
                 state.provider_accounts_registration
               ),
             %{} = account <- ProviderAccounts.for_slot(db, state.machine, :claude, "shared") do
          {:ok, account}
        else
          {:error, _} = error -> error
          _ -> {:error, :account_not_available_for_sign_in}
        end

      %{"loginState" => "removed"} ->
        {:error, :account_not_available_for_sign_in}

      account ->
        {:ok, account}
    end
  end

  defp commit_managed_home(config, state, module, slot, commit) do
    alias Tightbeam.{AccountWriter, AdapterCoordinator}

    db = state.provider_accounts_db
    harness = module.id()
    adapter_key = {harness, slot, state.machine}
    key = "#{harness}:#{slot}@#{state.machine}"
    coordinator = Map.get(config, :adapter_coordinator, AdapterCoordinator)
    slot_home = Homes.home_path(state.base_dir, state.machine, harness, slot)

    with {:ok, target} <- Tightbeam.Placement.account_target(config, state.machine),
         {:ok, lease} <- AccountWriter.reserve_replacement(db, key, target, slot_home) do
      result =
        with :ok <- close_replacement_slot(coordinator, db, adapter_key) do
          commit.()
        end

      case AccountWriter.settle(db, key, lease) do
        {:ok, true} -> result
        _ -> {:error, :unconfirmed_writer_settlement}
      end
    end
  end

  defp mark_login_home_signed_in(db, id, identity, lease) do
    home = %{epoch: lease.id, path: lease.path}

    case Tightbeam.ProviderAccounts.mark_signed_in(db, id, identity, :subscription, home) do
      {:ok, :ok} -> :ok
      {:ok, {:error, _} = error} -> error
      {:error, _} = error -> error
    end
  end

  defp native_claude_ready(config, state, %{path: home, executable: executable}) do
    target = credential_target(state)

    Harness.Claude.account_complete_sign_in(
      target,
      home,
      sign_in_opts(config, state) ++ [executable: executable]
    )
  end

  defp native_claude_path_prefix(%{base_dir: _} = config, host) do
    path = Tightbeam.Placement.toolchain_path_preview(config, host)
    prefix = String.trim_trailing(path, ":$PATH")
    suffix = if prefix == path, do: "", else: ~s(:"$PATH")
    "PATH=" <> Tightbeam.Harness.Support.shell_quote(prefix) <> suffix <> " "
  end

  defp native_claude_path_prefix(_config, _host), do: ""

  defp install_account_stage(config, state, provider, account, staging_dir, kind) do
    alias Tightbeam.Harness.Support

    source = staged_path(provider, staging_dir)
    db = state.provider_accounts_db

    with {:ok, %{target: target, slot_home: slot_home} = context} <-
           account_target(config, account) do
      context = %{context | home: slot_home}
      helper = Path.join(target.host_config[:cli_bin] || target.cli_bin, "tightbeam")
      provider_name = Atom.to_string(provider)
      kind_args = if kind == :api_key, do: ["--api-key"], else: []
      inspect_argv = [helper, "account-identity", provider_name, source] ++ kind_args
      script = "exec " <> Enum.map_join(inspect_argv, " ", &Support.shell_quote/1)

      with {output, 0} <- target.sh.(Support.catalog_probe_argv(target.host_config.ssh, script)),
           {:ok, %{"stagedSha256" => digest} = staged} <- JSON.decode(output),
           {:ok, identity} <- staged_login_identity(db, account, staged, kind) do
        slot = account["slot"]
        destination = credential_path(state.base_dir, state.machine, provider, slot)

        argv =
          [helper, "account-promote", provider_name, source, destination, digest] ++ kind_args

        event =
          if kind == :subscription and is_binary(account["identityKey"]) and
               account["identityKey"] == staged["identityKey"],
             do: :resigned_same_identity,
             else: :signed_in

        account = Map.put(account, "kind", to_string(kind))

        replace_account_credential(
          config,
          state,
          provider,
          account,
          identity,
          context,
          {argv, event}
        )
      else
        {:error, _reason} = error ->
          error

        {output, status} when is_binary(output) and is_integer(status) ->
          log_identity_helper_failure(status, output)
          {:error, :staged_credential_identity_unavailable}

        _ ->
          {:error, :staged_credential_identity_unavailable}
      end
    end
  end

  # The helper's refusal names only the decode class, position or I/O cause,
  # never credential bytes. Keep its first line, bounded.
  defp log_identity_helper_failure(status, output) do
    line =
      output
      |> String.split("\n", trim: true)
      |> List.first("")
      |> String.slice(0, 240)

    Logger.warning("staged credential identity check exited #{status}: #{line}")
  end

  defp staged_login_identity(db, account, staged, :subscription),
    do: Tightbeam.ProviderAccounts.check_sign_in_identity(db, account, staged)

  defp staged_login_identity(_db, _account, staged, :api_key), do: {:ok, staged}

  defp replace_account_credential(
         config,
         state,
         provider,
         account,
         identity,
         %{target: target, home: home, slot_home: slot_home},
         {argv, event}
       ) do
    alias Tightbeam.{AccountWriter, AdapterCoordinator, ProviderAccounts}

    db = state.provider_accounts_db
    harness = harness_id(provider)
    slot = account["slot"]
    adapter_key = {harness, slot, state.machine}
    key = "#{harness}:#{slot}@#{state.machine}"
    coordinator = Map.get(config, :adapter_coordinator, AdapterCoordinator)
    desired = %{harness: harness, machine: state.machine, rails: Rails.hook_settings(harness)}

    with {:ok, lease} <- AccountWriter.reserve_replacement(db, key, target, slot_home) do
      result =
        with :ok <- close_replacement_slot(coordinator, db, adapter_key),
             %{home_path: ^home} <- Homes.project_account(target, desired, slot),
             {:ok, :ok} <- ProviderAccounts.mark_replacement_pending(db, account["id"]),
             :ok <- write_account_pending_metadata(state, provider, account),
             {:ok, {_output, 0}} <-
               AccountWriter.run_replacement(db, key, target, slot_home, lease, argv) do
          publish_account_login(db, state, provider, account, identity)
        else
          {:error, _reason} = error -> error
          {:ok, {:error, reason}} -> {:error, reason}
          {:ok, {_output, _status}} -> {:error, :staged_credential_install_failed}
        end

      if result == {:error, :unconfirmed_writer_settlement} do
        result
      else
        case AccountWriter.settle(db, key, lease) do
          {:ok, true} ->
            if match?({:ok, _}, result) do
              notify_account_capacity(config, account["id"], event)
            end

            result

          _ ->
            {:error, :unconfirmed_writer_settlement}
        end
      end
    end
  end

  defp notify_account_capacity(config, account_id, event) do
    hook = Map.get(config, :capacity_account_changed, &account_capacity_changed/2)
    hook.(account_id, event)
    :ok
  end

  defp account_capacity_changed(account_id, event) do
    service = Tightbeam.Capacity.Service

    if Code.ensure_loaded?(service) and function_exported?(service, :account_changed, 2) do
      apply(service, :account_changed, [account_id, event])
    end
  end

  defp close_replacement_slot(coordinator, db, {harness, _slot, host} = key) do
    cond do
      GenServer.whereis(coordinator) ->
        Tightbeam.AdapterCoordinator.close_adapter(coordinator, key, :credential_replacement)

      key in Tightbeam.HarnessProcess.unresolved_route_keys(db, harness, host) ->
        {:error, :adapter_unresolved}

      true ->
        :ok
    end
  end

  defp write_account_pending_metadata(state, provider, account) do
    write_metadata_result(Map.put(state, :account_slot, account["slot"]), provider, %{
      "provider" => Atom.to_string(provider),
      "kind" => account["kind"],
      "onboarded" => false,
      "terminal" => false,
      "last_health" => "present_but_unverified"
    })
  end

  defp publish_account_login(db, state, provider, account, identity) do
    metadata = %{
      "provider" => Atom.to_string(provider),
      "kind" => account["kind"],
      "onboarded" => true,
      "terminal" => false,
      "last_health" => "onboarded",
      "onboarded_at_ms" => System.system_time(:millisecond)
    }

    with :ok <-
           write_metadata_result(
             Map.put(state, :account_slot, account["slot"]),
             provider,
             metadata
           ),
         {:ok, :ok} <-
           Tightbeam.ProviderAccounts.mark_signed_in(
             db,
             account["id"],
             identity,
             decode_kind(account["kind"]),
             if(provider == :anthropic, do: :canonical)
           ) do
      {:ok, identity}
    else
      {:ok, {:error, reason}} -> {:error, reason}
      {:error, _reason} = error -> error
    end
  end

  defp finish_staged_onboard(
         %{account_writer_config: config, provider_accounts_db: db} = state,
         provider,
         kind,
         path
       )
       when is_map(config) and provider in [:openai, :anthropic] and
              kind in [:subscription, :api_key] do
    case Tightbeam.ProviderAccounts.for_slot(db, state.machine, harness_id(provider), "shared") do
      %{"loginState" => "removed"} ->
        {{:error, :account_not_available_for_sign_in}, state}

      %{} = account ->
        case install_account_stage(config, state, provider, account, path, kind) do
          {:ok, _identity} -> finish_activation_notifications(state, provider)
          {:error, _} = error -> {error, state}
        end

      _ ->
        finish_legacy_staged_onboard(state, provider, kind, path)
    end
  end

  defp finish_staged_onboard(state, provider, kind, path),
    do: finish_legacy_staged_onboard(state, provider, kind, path)

  # A FAILED ONBOARDING LEAVES THE ORG FAILED — it never restores the previous
  # credential. Ruled by the operator 2026-08-14 after the credential-swap incident:
  # "we have no business adding security ON TOP of codex or claude logins."
  #
  # The substrate stores what the operator gave it and reports what the vendor
  # said when it was used. It holds no opinion about whether a vendor login is
  # valid — the vendor owns that, and the only honest test is a real turn.
  #
  # The restore this replaced was worse than a wedge. An operator whose login
  # fails believes the system is stopped, and may have CHOSEN that ("I was
  # running out of tokens anyway, I'll leave it logged out"). Silently reviving
  # the previous credential resumed real spend against an account they believed
  # was disconnected — a state contradicting the operator's model, which the
  # substrate must never construct. It also deadlocked recovery: activation
  # fails while the adapter's circuit is latched open, so every attempt to
  # install a WORKING credential was reverted, and the latch is guaranteed
  # precisely when the old credential has stopped working — the only reason
  # anyone swaps one. Failure correlated with need.
  #
  # ACCEPTED COST, explicitly: a bad login can now displace a working
  # credential. That is recoverable by signing in again, and it is honest.
  # ORDER IS THE INVARIANT: the durable not-onboarded marker commits BEFORE the
  # credential is installed (Sol xhigh review, blocking 1 and 2). Installing
  # first leaves two windows in which the PRIOR credential's `onboarded: true`
  # metadata outlives it and comes to describe the new, never-activated
  # candidate — so a restarted gateway reads the org healthy on a credential
  # nothing ever verified. That is the same lie the rollback told, reached from
  # the other side.
  #
  # Marking first means a metadata failure refuses while the store is still
  # untouched: prior credential, prior metadata, consistent with each other and
  # with what the operator was told. And a crash at any point after the mark
  # leaves the org readably failed, which is the honest reading of an
  # onboarding that did not finish.
  defp finish_legacy_staged_onboard(state, provider, kind, path) do
    with :ok <- prepare_staged_activation(state, provider, kind),
         {:ok, credential} <- install_staged!(state, provider, kind, path) do
      case activate_staged_credential(state, provider, kind, credential) do
        :ok -> finish_activation_notifications(state, provider)
        failure -> failed_finish(state, provider, kind, failure)
      end
    else
      failure -> {failure, state}
    end
  end

  defp finish_activation_notifications(state, provider) do
    result =
      with :ok <- notify_credential_present(state, provider),
           captured <- capture_sessions(state, provider),
           :ok <- state.resume.(provider) do
        publish_sessions(state, captured, :onboarded)
        :ok
      end

    {result, update_in(state.present_but_unverified, &Map.delete(&1, provider))}
  end

  defp prepare_staged_activation(state, provider, kind) do
    metadata_write_for_finish(fn ->
      write_metadata!(state, provider, %{
        "provider" => Atom.to_string(provider),
        "kind" => Atom.to_string(kind),
        "onboarded" => false,
        "terminal" => false,
        "last_health" => "present_but_unverified",
        "present_but_unverified" => %{
          "finish" => "credential activation has not committed"
        }
      })
    end)
  end

  defp activate_staged_credential(state, provider, kind, credential) do
    with :ok <- stop_for_staged_activation(state, provider),
         :ok <- start_for_finish(state, provider, kind),
         :ok <- mark_onboarded_for_finish(state, provider, kind, credential) do
      :ok
    end
  end

  # A staged credential is installed into the slot home itself, so a login
  # home committed for the shared slot by an account sign-in is retired.
  defp stop_for_staged_activation(%{provider_accounts_db: db} = state, provider)
       when not is_nil(db) do
    alias Tightbeam.ProviderAccounts

    module = Harness.account_module(provider)

    if module && ProviderAccounts.committed_home(db, state.machine, module.id(), "shared") do
      commit = fn ->
        case ProviderAccounts.retire_shared_home(db, state.machine, module.id()) do
          {:ok, :ok} -> :ok
          {:ok, {:error, _} = error} -> error
          {:error, _} = error -> error
        end
      end

      commit_shared_home_under_custody(state, provider, module, commit)
    else
      stop_for_finish(state, provider)
    end
  end

  defp stop_for_staged_activation(state, provider), do: stop_for_finish(state, provider)

  defp commit_shared_home_under_custody(state, provider, module, commit) do
    case state.commit_shared_claude_home do
      nil ->
        with :ok <- stop_for_finish(state, provider), do: commit.()

      commit_under_custody ->
        commit_under_custody.({module.id(), "shared", state.machine}, commit)
    end
  end

  defp stop_for_finish(state, provider) do
    case state.stop.(provider) do
      :ok -> :ok
      {:error, reason} -> {:error, {:credential_cleanup_failed, reason}}
    end
  end

  defp start_for_finish(state, provider, kind) do
    state.start.(provider, kind)
  rescue
    # The refusal is persisted and returned, so it keeps the exception type and
    # a redacted message; the stack goes only to the log.
    error ->
      diagnostic =
        ErrorDiagnostic.exception(error, __STACKTRACE__,
          operation: "credential_start",
          provider: Atom.to_string(provider)
        )

      Logger.warning("credential start raised: #{JSON.encode!(diagnostic)}")

      {:error,
       ErrorDiagnostic.diagnosed(
         {:credential_start_failed,
          {:exception, error.__struct__, ErrorDiagnostic.redact_text(Exception.message(error))}},
         diagnostic
       )}
  catch
    caught_kind, reason ->
      diagnostic =
        ErrorDiagnostic.caught(caught_kind, reason, __STACKTRACE__,
          operation: "credential_start",
          provider: Atom.to_string(provider)
        )

      Logger.warning("credential start caught: #{JSON.encode!(diagnostic)}")

      safe_reason = redact_caught_reason(reason)

      {:error,
       ErrorDiagnostic.diagnosed(
         {:credential_start_failed, {caught_kind, safe_reason}},
         diagnostic
       )}
  end

  defp redact_caught_reason(reason) when is_binary(reason),
    do: ErrorDiagnostic.redact_text(reason)

  defp redact_caught_reason(reason) do
    rendered = inspect(reason)
    redacted = ErrorDiagnostic.redact_text(rendered)
    if redacted == rendered, do: reason, else: redacted
  end

  defp mark_onboarded_for_finish(state, provider, kind, credential) do
    metadata_write_for_finish(fn -> mark_onboarded!(state, provider, kind, credential) end)
  end

  # Fail CLOSED and VISIBLE: the installed credential stays present, the org
  # reads as not-onboarded, and the durable cause keeps a redacted rendering of
  # the failure. The returned term retains its native classification and any
  # typed diagnostic. `status/1`
  # serves `present_but_unverified` from both the in-memory map and the durable
  # marker, so the refusal survives a gateway restart — a failed login must not
  # look healthy again just because the process bounced.
  #
  # If THIS marker write fails too, the durable cause falls back to the
  # pre-activation marker's "credential activation has not committed", which
  # `finish_staged_onboard/4` committed before anything was installed. That is
  # less specific than the vendor's own words — a known, accepted degradation
  # (Sol xhigh review, important 1) — but it still fails closed, which is the
  # property that matters. The failure term reaches the caller either way.
  defp failed_finish(state, provider, kind, failure) do
    cause = %{"finish" => ErrorDiagnostic.redact_text(inspect(failure))}

    cause =
      case failure do
        {:error, {:credential_cleanup_failed, _}} ->
          Map.merge(cause, %{
            "phase" => "cleanup",
            "recovery" =>
              "Allow the recorded harness process group to exit, then retry onboarding. " <>
                "If it remains, use session-diagnose to inspect it before operator cleanup; " <>
                "do not signal an unverified process group."
          })

        _ ->
          cause
      end

    marker_result =
      write_metadata_result(state, provider, %{
        "provider" => Atom.to_string(provider),
        "kind" => Atom.to_string(kind),
        "onboarded" => false,
        "terminal" => false,
        "last_health" => "present_but_unverified",
        "present_but_unverified" => cause
      })

    result =
      case marker_result do
        :ok ->
          failure

        {:error, marker_failure} ->
          {:error,
           {:onboarding_failed_and_marker_failed, %{finish: failure, marker: marker_failure}}}
      end

    {result, put_in(state.present_but_unverified[provider], cause)}
  end

  defp write_metadata_result(state, provider, metadata) do
    metadata_write_for_finish(fn -> write_metadata!(state, provider, metadata) end)
  end

  defp metadata_write_for_finish(write) do
    write.()
    :ok
  rescue
    error -> {:error, {:credential_metadata_write_failed, Exception.message(error)}}
  catch
    caught_kind, reason ->
      {:error, {:credential_metadata_write_failed, {caught_kind, reason}}}
  end

  defp mark_onboarded!(state, provider, kind, credential) do
    metadata = %{
      "provider" => Atom.to_string(provider),
      "kind" => Atom.to_string(kind),
      "onboarded" => true,
      "terminal" => false,
      "last_health" => "onboarded",
      "subscription_status" => Map.get(credential, :subscription_status)
    }

    metadata =
      if provider == :anthropic and kind == :subscription do
        # Non-secret timing evidence lets the credential owner distinguish the
        # first adapter status from later terminal reports without a provider probe.
        Map.put(metadata, "onboarded_at_ms", System.system_time(:millisecond))
      else
        metadata
      end

    write_metadata!(state, provider, metadata)

    :ok
  end

  defp metadata_path(state, provider) when is_map(state),
    do:
      metadata_path(
        state.base_dir,
        state.machine,
        provider,
        Map.get(state, :account_slot, "shared")
      )

  defp metadata_path(base_dir, machine, provider),
    do: metadata_path(base_dir, machine, provider, "shared")

  @doc false
  def metadata_path(base_dir, machine, provider, slot) when is_binary(base_dir) do
    filename =
      if provider == :local_openai, do: "local-openai-credential.json", else: "credential.json"

    Path.join([
      Homes.home_path(base_dir, machine, harness_id(provider), slot),
      ".tightbeam",
      filename
    ])
  end

  defp read_metadata(%{ssh: nil} = state, provider) do
    store = Homes.home_path(state.base_dir, state.machine, harness_id(provider))

    case File.lstat(store) do
      {:ok, %{type: :directory}} -> read_local_metadata(state, provider)
      {:ok, %{type: type}} -> unreadable_store(store, type, :directory)
      {:error, :enoent} -> {:ok, %{}}
      {:error, reason} -> unreadable_store(store, {:unreadable, reason}, :directory)
    end
  end

  defp read_metadata(state, provider) do
    store = Homes.home_path(state.base_dir, state.machine, harness_id(provider))

    case remote_test(state, "-L", store) do
      true ->
        unreadable_store(store, :symlink, :directory)

      false ->
        read_remote_store(state, provider, store)

      {:error, reason} ->
        unreadable_store(store, reason, :directory)
    end
  end

  defp read_local_metadata(state, provider) do
    path = metadata_path(state, provider)

    case File.read(path) do
      {:ok, bytes} -> decode_metadata(bytes, path)
      {:error, :enoent} -> {:ok, %{}}
      {:error, reason} -> unreadable_store(path, {:unreadable, reason}, :readable_file)
    end
  end

  defp read_remote_store(state, provider, store) do
    case remote_test(state, "-d", store) do
      true ->
        read_remote_metadata(state, provider)

      false ->
        classify_remote_non_directory(state, store)

      {:error, reason} ->
        unreadable_store(store, reason, :directory)
    end
  end

  defp classify_remote_non_directory(state, store) do
    case remote_test(state, "-f", store) do
      true ->
        unreadable_store(store, :regular, :directory)

      false ->
        case remote_test(state, "-e", store) do
          true -> unreadable_store(store, :other, :directory)
          false -> classify_remote_absence(state, store)
          {:error, reason} -> unreadable_store(store, reason, :directory)
        end

      {:error, reason} ->
        unreadable_store(store, reason, :directory)
    end
  end

  defp read_remote_metadata(state, provider) do
    path = metadata_path(state, provider)

    case remote_command(state, ["cat", path]) do
      {bytes, 0} ->
        decode_metadata(bytes, path)

      {_output, 1} ->
        {:ok, %{}}

      {output, status} ->
        unreadable_store(path, {:read_failed, status, String.trim(output)}, :readable_file)
    end
  end

  defp remote_test(state, operator, path) do
    case remote_command(state, ["test", operator, path]) do
      {_output, 0} -> true
      {_output, 1} -> false
      {output, status} -> {:error, {:probe_failed, status, String.trim(output)}}
    end
  end

  defp classify_remote_absence(state, store) do
    parent = Path.dirname(store)

    with true <- remote_test(state, "-d", parent),
         true <- remote_test(state, "-x", parent) do
      {:ok, %{}}
    else
      false -> unreadable_store(parent, :untraversable, :traversable_directory)
      {:error, reason} -> unreadable_store(parent, reason, :traversable_directory)
    end
  end

  defp decode_metadata(bytes, path) do
    case JSON.decode(bytes) do
      {:ok, metadata} when is_map(metadata) ->
        {:ok, metadata}

      {:ok, _other} ->
        unreadable_store(path, :invalid_json, :valid_json_object)

      {:error, reason} ->
        Logger.warning("credential metadata is not valid JSON (#{json_error_text(reason)})")
        unreadable_store(path, :invalid_json, :valid_json_object)
    end
  end

  defp unreadable_store(path, found, expected) do
    {:error, {:credential_store_unreadable, %{path: path, found: found, expected: expected}}}
  end

  defp write_metadata!(%{ssh: nil} = state, provider, metadata) do
    atomic_write!(metadata_path(state, provider), JSON.encode!(metadata))
  end

  defp write_metadata!(state, provider, metadata) do
    path = metadata_path(state, provider)
    temporary = path <> ".tmp-#{System.unique_integer([:positive])}"
    encoded = JSON.encode!(metadata)

    script =
      "mkdir -p #{shell_quote(Path.dirname(path))}; " <>
        "printf %s #{shell_quote(encoded)} > #{shell_quote(temporary)} && " <>
        "chmod 600 #{shell_quote(temporary)} && " <>
        "mv #{shell_quote(temporary)} #{shell_quote(path)} && " <>
        "chmod 600 #{shell_quote(path)}"

    remote_ok!(state, ["sh", "-c", shell_quote(script)])
  end

  defp credential_home_path(state, provider),
    do: credential_path(state.base_dir, state.machine, provider)

  # The harness and credential file for a provider come from the registered
  # adapters' own declarations, so registering a harness needs no edit here.
  defp harness_id(provider) do
    case Enum.find(Harness.known(), &(provider in Harness.runtime_credential_providers(&1))) do
      nil -> raise ArgumentError, "no registered harness uses provider #{inspect(provider)}"
      module -> module.id()
    end
  end

  @doc false
  def store_dir(base_dir, :cursor), do: Path.join([base_dir, "auth", "cursor"])

  defp credential_store_path(state, :cursor),
    do: Path.join([state.base_dir, "auth", "cursor", "api-key"])

  defp credential_filename(provider) do
    case Enum.find(Harness.known(), &(&1.credential_provider() == provider)) do
      nil -> raise ArgumentError, "no registered harness owns provider #{inspect(provider)}"
      module -> Harness.credential_file(module)
    end
  end

  # A harness without a provider credential file names its files only through
  # its adapter's account entries.
  defp home_credential_filename(provider) do
    case Enum.find(Harness.known(), &(&1.credential_provider() == provider)) do
      nil ->
        nil

      module ->
        Code.ensure_loaded!(module)
        if function_exported?(module, :credential_file, 0), do: module.credential_file()
    end
  end

  defp credential_present_at?(base_dir, _machine, :local_openai) do
    Enum.any?(Providers.list(base_dir), &match?({:ok, _}, Providers.read(base_dir, &1)))
  end

  defp credential_present_at?(base_dir, machine, provider) do
    module = Harness.module!(harness_id(provider))

    module.credential_ready?(
      %{base_dir: base_dir, host_name: machine, host_config: %{ssh: nil, base_dir: base_dir}},
      Homes.home_path(base_dir, machine, module.id())
    )
  end

  defp local_machine_name do
    Application.get_env(:tightbeam, :local_host_name) ||
      (
        {:ok, name} = :inet.gethostname()
        List.to_string(name)
      )
  end

  # The mode a provider's bank directory must carry, or nil to leave whatever
  # `mkdir` created. Cursor is the one owner-only (0700) provider: its key is a
  # bare secret with no harness home to fall back on, so a world-traversable
  # directory around a 0600 file is exposure the credential-park store exists to
  # close. The others keep the default here; tightening every provider to 0700
  # is a separate cross-provider change, not a rider on the cursor add. This is
  # the single source of truth for both the local and remote bank writes.
  defp bank_dir_mode(:cursor), do: 0o700
  defp bank_dir_mode(_provider), do: nil

  # `dir_mode` is opt-in and defaults to leaving the directory as `mkdir_p`
  # created it, so every existing caller is byte-for-byte unchanged. Cursor
  # passes 0o700 because its bank directory holds a bare secret with no harness
  # home to fall back on: the file is 0600, but a 0755 directory still lets any
  # same-box process TRAVERSE to it, and the credential-park contract is
  # owner-only at rest. This is scoped to the cursor write on purpose — widening
  # 0700 to every provider's bank directory changes openai/anthropic/fixture
  # behavior and is an adjudication for the dispatcher, not a change to smuggle
  # in under a cursor provider-add.
  defp atomic_write!(path, bytes, dir_mode \\ nil) do
    dir = Path.dirname(path)
    File.mkdir_p!(dir)
    if dir_mode, do: File.chmod!(dir, dir_mode)
    temporary = path <> ".tmp-#{System.unique_integer([:positive])}"
    File.write!(temporary, bytes)
    File.chmod!(temporary, 0o600)
    File.rename!(temporary, path)
    File.chmod!(path, 0o600)
  end

  defp onboard_openai(_state) do
    temporary =
      Path.join(
        System.tmp_dir!(),
        "tightbeam-codex-onboard-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(temporary)

    try do
      case System.cmd("codex", ["login", "--device-auth"],
             env: [{"CODEX_HOME", temporary}],
             stderr_to_stdout: true
           ) do
        {_output, 0} ->
          {:ok, %{bytes: File.read!(Path.join(temporary, "auth.json")), expires_at: nil}}

        {output, _status} ->
          {:error, {:device_auth_failed, String.trim(output)}}
      end
    after
      File.rm_rf!(temporary)
    end
  end

  # The staged FILENAME is per provider, not per kind: a host holds one active
  # credential per provider and the ceremony stages it under that provider's one
  # name. What differs by kind is the metadata written beside it. Stored metadata
  # never establishes expiry; only an observed provider 401 does that.
  defp staged_credential(:openai, kind, path) do
    case File.read(Path.join(path, "auth.json")) do
      {:ok, bytes} -> {:ok, Map.put(installed_metadata(:openai, kind), :bytes, bytes)}
      {:error, reason} -> {:error, {:device_auth_failed, reason}}
    end
  end

  # `.credentials.json` -- Claude Code's own name in its exact harness home. A
  # subscription credential is the OAuth
  # record it refreshes in place; an API key is a bare secret. Same path, two contents.
  defp staged_credential(:anthropic, kind, path) do
    case File.read(Path.join(path, ".credentials.json")) do
      {:ok, bytes} -> {:ok, Map.put(installed_metadata(:anthropic, kind), :bytes, bytes)}
      {:error, reason} -> {:error, {:setup_token_failed, reason}}
    end
  end

  # A bare API key staged under the provider's one name. Same basename the store
  # uses, matching the openai/anthropic staged-then-installed shape; the cursor
  # harness reads the banked file only to inject CURSOR_API_KEY at spawn.
  defp staged_credential(:cursor, kind, path) do
    case File.read(Path.join(path, "api-key")) do
      {:ok, bytes} -> {:ok, Map.put(installed_metadata(:cursor, kind), :bytes, bytes)}
      {:error, reason} -> {:error, {:cursor_api_key_failed, reason}}
    end
  end

  defp staged_credential(:opencode_go, kind, path) do
    case File.read(Path.join(path, "auth.json")) do
      {:ok, bytes} -> {:ok, Map.put(installed_metadata(:opencode_go, kind), :bytes, bytes)}
      {:error, reason} -> {:error, {:opencode_go_failed, reason}}
    end
  end

  defp staged_credential(:local_openai, kind, path) do
    case staged_local_openai_bytes(path) do
      {:ok, bytes} -> {:ok, Map.put(installed_metadata(:local_openai, kind), :bytes, bytes)}
      {:error, reason} -> {:error, {:local_openai_failed, reason}}
    end
  end

  defp staged_credential(:fixture_provider, kind, path) do
    case File.read(Path.join(path, "fixture.json")) do
      {:ok, bytes} -> {:ok, Map.put(installed_metadata(:fixture_provider, kind), :bytes, bytes)}
      {:error, reason} -> {:error, {:fixture_provider_failed, reason}}
    end
  end

  defp install_staged!(%{ssh: nil} = state, provider, kind, path) do
    with {:ok, credential} <- staged_credential(provider, kind, path),
         :ok <- write_credential!(state, provider, credential) do
      {:ok, credential}
    end
  end

  defp install_staged!(state, :local_openai, kind, path) do
    with {:ok, {name, file}} <- remote_staged_local_openai_file(state, path),
         source = Path.join(path, file),
         :ok <- remote_validate_local_openai_staged(state, source, name) do
      store = Providers.provider_path(state.base_dir, name)
      providers_dir = Providers.providers_dir(state.base_dir)

      script =
        "/bin/test -f #{shell_quote(source)} && " <>
          "/bin/mkdir -p #{shell_quote(providers_dir)} && " <>
          "/bin/chmod 600 #{shell_quote(source)} && " <>
          "/bin/mv #{shell_quote(source)} #{shell_quote(store)} && " <>
          "/bin/chmod 600 #{shell_quote(store)}"

      case remote_command(state, ["/bin/sh", "-c", shell_quote(script)]) do
        {_output, 0} ->
          reconcile_provider_homes(state, :local_openai)
          {:ok, installed_metadata(:local_openai, kind)}

        {output, status} ->
          {:error, {:credential_install_failed, status, String.trim(output)}}
      end
    else
      {:error, reason} -> {:error, {:local_openai_failed, reason}}
    end
  end

  defp install_staged!(state, provider, kind, path) do
    source = staged_path(provider, path)

    {store, dir_chmod} =
      case provider do
        :cursor ->
          store = credential_store_path(state, :cursor)

          # Cursor's bank directory is owner-only, remotely as it is locally:
          # the key is injected at spawn and never belongs in a harness home.
          {store, "chmod 700 #{shell_quote(Path.dirname(store))} && "}

        _other ->
          # The live target keeps all file-backed harness credentials in the
          # harness home. Preserve that layout for every existing provider.
          {credential_home_path(state, provider), ""}
      end

    dir = Path.dirname(store)

    script =
      "test -f #{shell_quote(source)} && " <>
        "mkdir -p #{shell_quote(dir)} && " <>
        dir_chmod <>
        "chmod 600 #{shell_quote(source)} && " <>
        "mv #{shell_quote(source)} #{shell_quote(store)} && " <>
        "chmod 600 #{shell_quote(store)}"

    case remote_command(state, ["sh", "-c", shell_quote(script)]) do
      {_output, 0} ->
        reconcile_provider_homes(state, provider)
        {:ok, installed_metadata(provider, kind)}

      {output, status} ->
        {:error, {:credential_install_failed, status, String.trim(output)}}
    end
  end

  # An API key does not expire and carries no subscription entitlement, so it
  # reports neither. Giving one a synthetic expiry would make `credential_status`
  # eventually demand a re-onboard for a credential that is still perfectly good.
  defp installed_metadata(_provider, :api_key), do: %{}

  defp installed_metadata(:anthropic, :subscription) do
    %{
      subscription_status: "supported"
    }
  end

  defp installed_metadata(_provider, :subscription), do: %{}

  defp daemon_credential_supported(%{ssh: nil}, :opencode_go), do: :ok

  defp daemon_credential_supported(%{ssh: nil}, _provider),
    do: {:error, :daemon_credential_provider_unsupported}

  defp daemon_credential_supported(_state, _provider),
    do: {:error, :daemon_credential_requires_local_host}

  defp read_daemon_credential(nil, _provider),
    do: {:error, :daemon_credentials_directory_unconfigured}

  defp read_daemon_credential(directory, :opencode_go) when is_binary(directory) do
    with :absolute <- Path.type(directory),
         {:ok, directory_stat} <- File.lstat(directory),
         :ok <- private_directory(directory_stat),
         path = Path.join(directory, "opencode-go-api-key"),
         {:ok, before} <- File.lstat(path),
         :ok <- private_regular_file(before),
         {:ok, key} <- File.read(path),
         {:ok, after_read} <- File.lstat(path),
         :ok <- unchanged_file(before, after_read),
         {:ok, key} <- nonempty_utf8_key(key) do
      {:ok, JSON.encode!(%{"opencode-go" => %{"type" => "api_key", "key" => key}})}
    else
      :relative -> {:error, :daemon_credentials_directory_not_absolute}
      {:error, reason} -> {:error, {:daemon_credential_unavailable, reason}}
    end
  end

  defp private_directory(%File.Stat{type: :directory, mode: mode}) do
    if Bitwise.band(mode, 0o077) == 0,
      do: :ok,
      else: {:error, :credentials_directory_not_private}
  end

  defp private_directory(%File.Stat{type: type}),
    do: {:error, {:credentials_directory_not_regular_directory, type}}

  defp private_regular_file(%File.Stat{type: :regular, mode: mode}) do
    if Bitwise.band(mode, 0o077) == 0,
      do: :ok,
      else: {:error, :credential_file_not_private}
  end

  defp private_regular_file(%File.Stat{type: type}),
    do: {:error, {:credential_file_not_regular, type}}

  defp unchanged_file(
         %File.Stat{inode: inode, major_device: device, size: size, mtime: mtime},
         %File.Stat{inode: inode, major_device: device, size: size, mtime: mtime}
       ),
       do: :ok

  defp unchanged_file(_before, _after), do: {:error, :credential_file_changed_during_read}

  defp nonempty_utf8_key(key) when is_binary(key) do
    if String.valid?(key) and String.trim(key) != "",
      do: {:ok, String.trim(key)},
      else: {:error, :credential_file_empty_or_not_utf8}
  end

  defp staged_path(:openai, path), do: Path.join(path, "auth.json")
  defp staged_path(:anthropic, path), do: Path.join(path, ".credentials.json")
  defp staged_path(:cursor, path), do: Path.join(path, "api-key")
  defp staged_path(:opencode_go, path), do: Path.join(path, "auth.json")
  defp staged_path(:local_openai, path), do: staged_local_openai_path!(path)
  defp staged_path(:fixture_provider, path), do: Path.join(path, "fixture.json")

  defp onboarding_staging_path(%{ssh: nil}, provider) do
    Path.join(
      System.tmp_dir!(),
      "tightbeam-#{provider}-onboard-#{System.unique_integer([:positive])}"
    )
  end

  defp onboarding_staging_path(state, provider) do
    Path.join([
      state.base_dir,
      "staging",
      "credential-onboarding",
      "#{provider}-#{System.unique_integer([:positive])}"
    ])
  end

  defp begin_shared_onboard(state, provider, mode) do
    state = state |> cancel_status_reads(provider) |> expire_lease(provider)
    {previous, pending} = Map.pop(state.pending, provider)
    state = %{state | pending: pending}

    if previous, do: cleanup_staging!(state, previous.path)

    with :ok <- state.gate.(provider) do
      lease = prepare_onboarding_lease(state, provider, "shared", mode)
      {:reply, onboarding_lease_reply(lease), put_in(state.pending[provider], lease)}
    else
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  defp prepare_onboarding_lease(state, provider, slot, mode) do
    id = Tightbeam.Id.uuid4()

    lease =
      case mode do
        :staged_file ->
          path = onboarding_staging_path(state, provider)
          :ok = prepare_staging!(state, path)
          %{path: path, mode: :staged_file}

        {:native_cli, executable} ->
          module = Harness.Claude
          path = prepare_login_home!(state, module, slot, id)
          %{path: path, mode: :native_cli, executable: executable}

        {:login_home, module} ->
          path = prepare_login_home!(state, module, slot, id)
          %{path: path, mode: :login_home, module: module}
      end

    Map.merge(lease, %{id: id, expires_at: state.now.() + div(state.onboarding_lease_ms, 1000)})
  end

  # Every sign-in writes a fresh login home. The serving home moves to it only
  # when the sign-in completes, so a running login is never written under.
  defp prepare_login_home!(state, module, slot, id) do
    slot_home = Homes.home_path(state.base_dir, state.machine, module.id(), slot)
    path = Homes.login_home(slot_home, id)
    :ok = prepare_native_home!(state, path)
    :ok = Homes.link_account_conversations(credential_target(state), state.machine, module, path)
    path
  end

  defp onboarding_lease_reply(%{mode: :native_cli, path: path, id: id, executable: executable}),
    do: {:ok, path, id, executable}

  defp onboarding_lease_reply(%{path: path, id: id}), do: {:ok, path, id}

  defp prepare_native_home!(%{ssh: nil} = state, path) do
    :ok = prepare_staging!(state, path)
    File.chmod!(path, 0o700)
  end

  defp prepare_native_home!(state, path) do
    quote = &Tightbeam.Harness.Support.shell_quote/1
    remote_ok!(state, ["sh", "-c", quote.("umask 077; mkdir -p #{quote.(path)}")])
  end

  defp prepare_staging!(%{ssh: nil}, path) do
    File.mkdir_p!(path)
    :ok
  end

  defp prepare_staging!(state, path) do
    remote_ok!(state, ["mkdir", "-p", path])
  end

  defp cleanup_staging!(%{ssh: nil}, path) do
    File.rm_rf!(path)
    :ok
  end

  defp cleanup_staging!(state, path) do
    remote_ok!(state, ["rm", "-rf", "--", Tightbeam.Harness.Support.shell_quote(path)])
  end

  defp remote_ok!(state, command) do
    case remote_command(state, command) do
      {_output, 0} -> :ok
      {output, status} -> raise "remote credential command failed (#{status}): #{output}"
    end
  end

  defp remote_command(state, command) do
    case state.ssh_bin do
      path when is_binary(path) and path != "" ->
        state.sh.([path | @ssh_opts] ++ [state.ssh | command])

      _ ->
        {"ssh executable not found", 127}
    end
  end

  defp system_cmd([binary | args]) do
    System.cmd(binary, args, stderr_to_stdout: true)
  end

  defp system_cmd_out([binary | args]), do: System.cmd(binary, args)

  defp shell_quote(value) do
    "'" <> String.replace(value, "'", "'\"'\"'") <> "'"
  end

  defp provider_name_from_bytes(bytes) do
    with {:ok, %{"name" => name}} <- JSON.decode(bytes),
         {:ok, name} <- Providers.validate_name(name) do
      {:ok, name}
    else
      _ -> {:error, :invalid_local_openai_name}
    end
  end

  # The staging directory belongs to the target host when onboarding over SSH.
  # Read only its one safe filename, then address that exact path in the remote
  # move. The credential bytes never come back to this process.
  defp remote_staged_local_openai_file(state, path) do
    case remote_command(state, ["/bin/ls", "-1", path]) do
      {output, 0} ->
        files = String.split(output, "\n", trim: true)
        json_files = Enum.filter(files, &String.ends_with?(&1, ".json"))

        case json_files do
          [file] ->
            name = String.trim_trailing(file, ".json")

            with {:ok, name} <- Providers.validate_name(name),
                 true <- file == "#{name}.json" do
              {:ok, {name, file}}
            else
              false -> {:error, :invalid_staged_local_openai_filename}
              {:error, reason} -> {:error, reason}
            end

          [] ->
            {:error, :missing_staged_local_openai}

          many ->
            {:error, {:ambiguous_staged_local_openai, many}}
        end

      {output, status} ->
        {:error, {:staging_list_failed, status, String.trim(output)}}
    end
  end

  defp remote_validate_local_openai_staged(state, path, expected_name) do
    with {:ok, node} <- remote_node_for_staged_validation(state),
         script = remote_local_openai_validator(node, path, expected_name),
         {output, 0} <- remote_command(state, ["/bin/sh", "-c", shell_quote(script)]),
         true <- String.trim(output) == "__TIGHTBEAM_LOCAL_OPENAI_VALID__" do
      :ok
    else
      {:error, reason} -> {:error, {:staged_local_openai_validation_failed, reason}}
      {_output, status} -> {:error, {:staged_local_openai_validation_failed, {:exit, status}}}
      false -> {:error, {:staged_local_openai_validation_failed, :invalid_result}}
    end
  end

  defp remote_node_for_staged_validation(state) do
    candidates = ["/usr/bin/node", "/opt/homebrew/bin/node", "/usr/local/bin/node"]

    Enum.find_value(candidates, fn node ->
      case remote_command(state, ["/bin/test", "-x", node]) do
        {_output, 0} -> {:ok, node}
        _ -> nil
      end
    end) || {:error, :remote_node_unavailable}
  end

  defp remote_local_openai_validator(node, path, expected_name) do
    javascript = """
    const fs = require("fs");
    try {
      const source = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
      if (!source || typeof source !== "object" || Array.isArray(source)) process.exit(65);
      if (typeof source.name !== "string") process.exit(65);
      const name = source.name.trim();
      if (!/^[a-z][a-z0-9-]*$/.test(name) || name.toLowerCase() === "opencode-go" ||
          name !== process.argv[2]) process.exit(65);
      if (source.type !== "local-openai") process.exit(65);
      const endpoint = typeof source.endpoint === "string" ? source.endpoint.trim() : "";
      if (endpoint === "" || (!endpoint.startsWith("http://") && !endpoint.startsWith("https://"))) process.exit(65);
      if (Object.prototype.hasOwnProperty.call(source, "apiKey") &&
          (typeof source.apiKey !== "string" || source.apiKey.trim() === "")) process.exit(65);
      process.stdout.write("__TIGHTBEAM_LOCAL_OPENAI_VALID__\\n");
    } catch (_) {
      process.exit(65);
    }
    """

    "#{shell_quote(node)} -e #{shell_quote(javascript)} #{shell_quote(path)} #{shell_quote(expected_name)}"
  end

  defp staged_local_openai_bytes(path) do
    case staged_local_openai_path(path) do
      {:ok, file} -> File.read(file)
      error -> error
    end
  end

  defp staged_local_openai_path!(path) do
    case staged_local_openai_path(path) do
      {:ok, file} -> file
      {:error, reason} -> raise "local-openai staging file missing: #{inspect(reason)}"
    end
  end

  defp staged_local_openai_path(path) do
    case File.ls(path) do
      {:ok, files} ->
        json_files = Enum.filter(files, &String.ends_with?(&1, ".json"))

        case json_files do
          [one] -> {:ok, Path.join(path, one)}
          [] -> {:error, :missing_staged_local_openai}
          many -> {:error, {:ambiguous_staged_local_openai, many}}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end
end
