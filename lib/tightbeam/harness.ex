defmodule Tightbeam.Harness do
  # Developer-only adding-a-harness checklist; read at compile time and not shipped.
  @bundle_path Path.expand("harness/bundle.json", __DIR__)
  @external_resource @bundle_path
  @bundle @bundle_path |> File.read!() |> JSON.decode!()
  @registry_path Application.app_dir(:tightbeam, "priv/harness_registry.json")
  @external_resource @registry_path
  @registry_rows @registry_path |> File.read!() |> JSON.decode!()
  @production_registry @registry_rows
                       |> Enum.reject(&(&1["enabled"] == false))
                       |> Enum.map(fn row ->
                         row["module"] |> String.split(".") |> Module.concat()
                       end)
  @dormant_registry @registry_rows
                    |> Enum.filter(&(&1["enabled"] == false))
                    |> Enum.map(fn row ->
                      row["module"] |> String.split(".") |> Module.concat()
                    end)
  @fixture_harness? Application.compile_env(:tightbeam, :fixture_harness, false)
  @registered_modules Map.new(@registry_rows, fn row ->
                        module = row["module"] |> String.split(".") |> Module.concat()
                        {String.to_atom(row["id"]), module}
                      end)
  @onboarding_providers (for row <- @registry_rows,
                             %{"command" => command, "id" => id, "ceremony" => ceremony} <-
                               Map.get(row, "providers", []),
                             into: %{} do
                           {command, {String.to_atom(id), ceremony}}
                         end)
  # Providers whose machine-default subscription signs in to a fresh login home
  # through the adapter's own sign-in.
  @login_home_ceremonies for row <- @registry_rows,
                             %{"ceremony" => ceremony, "subscription_sign_in" => "login-home"} <-
                               Map.get(row, "providers", []),
                             do: ceremony
  @provider_modules (for row <- @registry_rows,
                         %{"id" => provider} <- Map.get(row, "providers", []),
                         into: %{} do
                       {String.to_atom(provider),
                        Map.fetch!(@registered_modules, String.to_atom(row["id"]))}
                     end)
  # Harnesses that sign in with the API keys other harnesses hold.
  @borrowers for row <- @registry_rows,
                 row["borrows_sign_ins"] == true,
                 do: Map.fetch!(@registered_modules, String.to_atom(row["id"]))
  @optional_harnesses for row <- @registry_rows,
                          row["optional"] == true,
                          do: Map.fetch!(@registered_modules, String.to_atom(row["id"]))
  @host_programs for row <- @registry_rows,
                     row["adapter"] == "host-program",
                     do: Map.fetch!(@registered_modules, String.to_atom(row["id"]))
  @bundle_checklist Enum.map_join(@bundle["obligations"], "\n", fn obligation ->
                      "- `#{obligation["id"]}` — #{obligation["title"]}: " <>
                        obligation["description"]
                    end)

  @moduledoc """
  Stateless adapter boundary for every supported agent harness.

  Callers select a module from this registry and state intent. Harness
  implementations own their literals and perform the harness-shaped effects.

  Adding a harness is one bundle satisfaction surface:

  #{@bundle_checklist}
  """

  alias Tightbeam.Harness.{FailureEvidence, Fixture}

  @type target :: map()
  @type launch_plan :: keyword()
  @type launch_probe_command ::
          [String.t()]
          | {:harness_launch_probe, [String.t()], [{String.t(), String.t() | nil}]}
  @type launch_refusal :: %{
          required(:code) => String.t(),
          required(:message) => String.t(),
          optional(:details) => map()
        }
  @type preflight_result :: {:ok, keyword()} | {:error, launch_refusal()}
  @type launch_result :: {:ok, launch_plan()} | {:error, launch_refusal()}
  @type ensure_result :: {:ok, String.t()} | {:error, launch_refusal()}
  @type credential_migration_result ::
          :ok
          | {:error, %{path: String.t(), source: String.t(), reason: atom()}}
  @type probe_result ::
          {:ok, %{bin: String.t(), version: String.t()}}
          | {:error, :not_found | {:exec_failed, String.t()} | launch_refusal()}
  @type desired_home :: map()
  @type credential_liveness ::
          :live | {:dead, term()} | {:unknown, term()}

  @callback id() :: atom()
  @callback wire_name() :: String.t()
  @callback credential_provider() :: atom()
  @callback route_credential_providers(Tightbeam.Model.t() | nil) :: [atom()]
  @callback native_shared_login_readiness(term()) :: :ready | :unavailable | nil
  @callback legacy_credential_names(atom(), Tightbeam.Model.t() | nil) :: [String.t()] | nil
  @callback runtime_credential_providers() :: [atom()]
  @callback persisted_credential_provider(term()) :: atom()
  @callback session_adapter_key(String.t(), String.t()) :: Tightbeam.Placement.adapter_key()
  @callback adapter_identity_scope(term()) :: :readiness | {:session, binary()} | :none
  @callback runtime_launch_opts(keyword(), map(), String.t()) :: keyword()
  @callback historical_credential_provider(String.t() | nil) :: atom() | nil
  @callback route_credential_names(
              Tightbeam.Model.t() | nil,
              atom(),
              :catalog | (-> {:ok, target()} | {:error, term()})
            ) :: {:ok, [String.t()]} | :error
  @callback credential_env_vars() :: [String.t()]
  @doc """
  The file in a harness home that holds the `credential_provider/0` credential.
  A harness whose credential is not a file in its home leaves this out.
  """
  @callback credential_file() :: String.t()

  @doc """
  The model a fresh org runs on this harness when nobody has chosen one.

  A CONSTANT in the boot path used to name claude-sonnet-5 whatever harness was
  in play, so a codex-only box defaulted to a model its harness cannot run and
  failed on the first turn naming a vendor the operator never installed
  (the operator, 2026-08-04). Each harness names its own.
  """
  @callback default_model() :: Tightbeam.Model.t()
  @callback install_package() :: binary()
  @doc """
  The vendor CLI this harness invokes directly.

  An operator prerequisite, never something Tight Beam installs: assimilation puts
  Tight Beam's own plumbing on a satellite -- adapters, CLI, base dir -- and enabling
  a harness there presupposes this binary is already on that machine's PATH. It is
  projected on the wire so the satellite probe can check for it by name.
  """
  @callback cli_binary() :: binary()
  @callback wire_projection() :: binary()
  @callback preflight_launch(target(), String.t(), keyword()) :: preflight_result()
  @callback prepare_launch(target(), String.t(), keyword()) :: launch_plan() | launch_result()
  @callback check_launch(
              launch_plan(),
              String.t(),
              (launch_probe_command() -> {String.t(), integer()})
            ) :: launch_result()
  @callback ensure_adapter(target()) :: ensure_result()
  @callback session_config(map(), binary()) :: map()
  @doc "Optional harness-owned metadata for loading an existing ACP session."
  @callback session_load_meta(map(), binary()) :: map()
  @doc "An evidenced ACP submission limit across all text parts, in Unicode scalar values."
  @callback submission_text_limit() :: pos_integer() | nil
  @doc "Optional per-thread guidance projection before the first model turn."
  @callback project_session_identity(target(), String.t(), binary()) :: :ok | {:error, term()}
  @doc "Optional verification that the projected hook ran during an adapter gate."
  @callback verify_session_identity_hook(target(), String.t()) :: :ok | {:error, term()}
  @doc "The harness-owned leaf entries of a projected home."
  @callback owned_home_entries() :: [String.t()]
  @callback reconcile_home(target(), String.t(), desired_home()) :: map()

  @typedoc """
  How a person signs one login home in, using the vendor's own sign-in.

  `"program"` runs `argv` interactively on the login's host with `env` set
  and every name in `unset` removed. `"secret"` prompts for `prompt` without
  echo and writes `template` to `path` with the literal `{{secret}}` replaced
  by the entered value. The CLI carries out either step and knows nothing else
  about the harness.

  A program step may also name `"label"` (what the operator is told is
  running), `"deliverable"` (`"browserUrl"` or `"deviceCode"`: what the
  program prints that the operator needs while it runs; anything printed that
  does not parse is delivered as its raw tail), `"deliverableTimeoutSeconds"`
  (how long that deliverable stays good) and `"expect"` (absolute paths the
  program must leave non-empty, for a vendor sign-in that exits zero when
  cancelled).
  """
  @type account_sign_in ::
          %{
            required(String.t()) => term()
          }
  @type account_identity :: %{
          optional(String.t()) => String.t() | nil
        }

  @doc """
  The entries of a login home shared with every other login of this harness
  on the host, as `{relative_entry, shared_absolute_path}`.

  Each provider account signs in to its own home. Linking these entries keeps
  conversations continuous when a session moves between logins.
  """
  @callback account_shared_entries(target(), String.t()) :: [{String.t(), String.t()}]
  @doc """
  Describe how an operator's API key is staged for this harness, in the same
  step shape as `account_sign_in/3`, for the staging directory `path`. The CLI
  reads the key from stdin and validates it first. A `"secret"` step writes
  the key through `"template"` to `"path"`; a `"program"` step with
  `"stdin" => "secret"` runs the program with the key on stdin. Optional: a
  harness without it takes no API key.

  The step also names, for the CLI:

    * `"keyVariable"`: the environment variable the vendor's own tools read
      the key from, used in the hint that shows how to pipe it in.
    * `"validate"`: the one request that checks the key with the vendor
      before anything is staged. `"name"` is the vendor's name for messages;
      `"method"` (`"GET"` or `"POST"`), `"url"`, `"headers"` and an optional
      JSON `"body"` describe the request. Header values and body strings may
      use `{{secret}}`, `{{secretBasic}}` (HTTP Basic credentials with the key
      as username and an empty password), `{{requestId}}` and `{{model}}`.
      `"model"`, when present, is `%{"setting" => name, "prefix" => prefix}`:
      `{{model}}` is the operator's `name` setting with `prefix` removed, and
      the check refuses to run when it does not start with `prefix`.
      `"rejectedStatuses"` lists the HTTP statuses that mean the key itself is
      bad; without it, any refusal does. Any other refusal is reported as
      not establishing that the key is invalid.
  """
  @callback api_key_sign_in(target(), String.t(), keyword()) ::
              {:ok, account_sign_in()} | {:error, launch_refusal()}
  @doc "Describe the vendor's own sign-in for one login home. See `t:account_sign_in/0`."
  @callback account_sign_in(target(), String.t(), keyword()) ::
              {:ok, account_sign_in()} | {:error, launch_refusal()}
  @doc """
  Confirm that a login home now holds a completed sign-in and report its
  identity: `%{"identityKey" => key}` when the provider exposes a stable
  account identifier, otherwise `%{"identityReason" => reason}`.
  `opts[:sign_in]` is the step `account_sign_in/3` returned when this sign-in
  began, when the gateway still holds it.
  """
  @callback account_complete_sign_in(target(), String.t(), keyword()) ::
              {:ok, account_identity()} | {:error, term()}
  @doc "Login-home entries that hold the login's credential, removed with the login."
  @callback account_credential_entries() :: [String.t()]
  @doc """
  How a sign-in's login is deleted when its account is removed with its
  credential. `:files` deletes `account_credential_entries/0` from the login
  home; this is the answer when the callback is not implemented. `{:refuse,
  reason}` means the vendor may keep the login outside the login home (for
  example in an OS keychain), so deleting files would not remove it: removal
  with credential deletion is refused with `reason` and the account is kept.
  """
  @callback account_credential_removal() :: :files | {:refuse, atom()}
  @doc """
  Why a credential's bytes are present but unusable, or nil when nothing in
  them is known to be hollow. Checked before the credential is banked.
  """
  @callback credential_hollow_reason(binary()) :: String.t() | nil
  @doc "The exact bytes written to the harness home for a banked credential."
  @callback banked_credential(binary()) :: binary()
  @doc "Extra credential metadata recorded when a credential of this kind is onboarded."
  @callback onboarded_metadata(:subscription | :api_key) :: map()
  @doc """
  The credential format the host's `tightbeam account-identity` helper reads
  for this harness's banked credential, or nil when it reads none.
  """
  @callback credential_format() :: String.t() | nil
  @doc "Whether `recheck_credential/4` checks credentials for this harness."
  @callback rechecks_credential?() :: boolean()
  @doc """
  Check a banked credential against its provider, including whether it has
  expired, or `:unsupported` when the harness has no such check.
  """
  @callback recheck_credential(target(), String.t(), :subscription | :api_key, keyword()) ::
              credential_liveness() | :unsupported
  @doc """
  Decide whether authentication evidence from a running harness means its
  credential is no longer usable: `:terminal`, `:not_terminal`, `:ignored`
  when the credential was confirmed live, or `{:error, reason}`.
  `opts[:kind]` is the banked credential kind and `opts[:transport]` the
  probe transport.
  """
  @callback confirm_terminal_auth(target(), String.t(), map(), keyword()) ::
              :terminal | :not_terminal | :ignored | {:error, term()}
  @doc """
  Whether authentication evidence is ambiguous until `confirm_terminal_auth/4`
  checks it. When the credential owner cannot run that check, ambiguous
  evidence is not recorded as a dead credential. Defaults to false.
  """
  @callback auth_event_needs_confirmation?(map()) :: boolean()
  @doc """
  The directory outside the harness home that the harness reads its banked
  credential from, given the gateway base directory and the home, or nil.
  """
  @callback credential_auth_dir(String.t(), String.t()) :: String.t() | nil
  @doc """
  Called after a credential is banked, with the directory it was banked in,
  for any non-secret files the harness keeps beside it. Optional.
  """
  @callback credential_banked(String.t()) :: :ok
  @doc """
  Read this harness's credential from the daemon's owner-only credentials
  directory, returning the bytes to bank. Optional: a harness without it
  cannot be onboarded from that directory.
  """
  @callback daemon_credential(String.t()) :: {:ok, binary()} | {:error, term()}
  @doc """
  Whether this harness's API key is the login of a usage plan, as a
  subscription sign-in is elsewhere, so an account signed in with one takes
  part in automatic switching. Optional: an API key is metered and does not.
  """
  @callback api_key_is_plan?() :: boolean()
  @doc """
  Flags a recovery hint adds to `tightbeam onboard <provider>` so the command
  parses, such as `" --api-key"`. Optional; defaults to none.
  """
  @callback onboard_command_flags() :: String.t()

  @typedoc """
  What core hands an adapter to renew one sign-in: the model catalog's probe
  context (`host_name`, `base_dir`, `host_config`, `options` with `:sh`, `:db`
  and `:account_writer_config`), the `sign_in` being asked about and the
  `credential_kind` it holds. `sign_in` names its `"host"`, `"harness"` and
  `"slot"` (`shared`, or a separate account's), and is the provider account row
  when there is one. `Tightbeam.Harness.Support.sign_in_home/2` resolves its
  home; an adapter never assumes the shared slot.
  """
  @type sign_in_context :: map()

  @doc """
  When the sign-in in `context` is next due for a
  renewal, as wall-clock milliseconds, or `{:no_renewal, reason}` when it has
  nothing to renew there, saying why in plain words. Every adapter answers.
  The adapter judges from what it can see without reading token bytes, such as
  the modification time of the sign-in file its harness rewrites on renewal.
  """
  @callback sign_in_renewal_due(sign_in_context()) ::
              {:due_at, integer()} | {:no_renewal, String.t()}

  @doc """
  Ask the harness to renew the sign-in in `context`, through the
  vendor's own supported mechanism. `:renewed` means the harness renewed it;
  `{:not_renewed, reason}` means the attempt was made or refused and did not
  renew it; `{:no_renewal, reason}` as for `c:sign_in_renewal_due/1`.
  """
  @callback renew_sign_in(sign_in_context()) ::
              :renewed | {:not_renewed, term()} | {:no_renewal, String.t()}

  @doc """
  Whether `c:renew_sign_in/1` runs as the sign-in home's account writer
  (`Tightbeam.Credentials.with_idle_account_writer/4`), which must not share
  the home with a running harness. Launches of such a harness hold that home's
  writer lock while sign-in renewal is on. The lock has one holder at a time, so
  a harness that runs several processes in one home answers false.
  """
  @callback renews_as_account_writer?() :: boolean()

  @typedoc """
  What a harness needs inside an archetype sandbox, beyond its private home, the
  workdir and the pinned adapters, which every sandboxed session gets.

    * `domains` - its model API and sign-in renewal endpoints: `host`, `*.host`,
      optionally with `:port`.
    * `read`, `write` - absolute paths it reads or writes while running. A write
      path is created when it is missing. Never name one that holds something
      another session runs or takes as instructions.
    * `protect` - paths inside its home that Tightbeam writes, read-only here.
    * `executables` - programs it starts from outside the system directories: a
      name on `PATH`, an absolute path, or `$NAME` for a path in a variable.
    * `env` - host variables it reads that its launch plan does not set.
    * `switches` - sandbox-runtime settings it cannot run without on macOS, such
      as `allowPty`. Linux ignores them.
  """
  @type sandbox_needs :: %{
          domains: [String.t()],
          read: [String.t()],
          write: [String.t()],
          protect: [String.t()],
          executables: [String.t()],
          env: [String.t()],
          switches: [String.t()]
        }

  @doc """
  What a sandboxed session's private home starts with, taken from the home the
  account's other sessions use. Each entry is its path in the home and the file
  it comes from.

    * `sign_in` - a sign-in the harness renews, with the names of the fields a
      renewal rewrites. The account's file is kept in step while the session runs,
      and a sandboxed renewal reaches it, but only those fields. Name none a
      harness would run, look up or connect to.
    * `copy` - settings the harness needs, and a sign-in it does not renew,
      copied afresh at every launch.
    * `keep` - paths (with `*`) in the home that outlive a launch, such as
      conversations that must not be shared with the account's other sessions.
  """
  @callback sandbox_home(target(), String.t()) :: %{
              sign_in: [{String.t(), String.t(), [String.t()]}],
              copy: [{String.t(), String.t()}],
              keep: [String.t()]
            }

  @doc """
  Declare what this harness needs inside an archetype sandbox (`docs/SANDBOX.md`).

  The context has the session's `workdir`, with its links followed, the
  harness's `shared_home` on the host, `env`, the variables its launch plan sets,
  and `granted_env`, the names of those its archetype passes through.
  `{:refuse, message}` stops the launch and shows the message.
  """
  @callback sandbox_needs(target(), String.t(), %{
              workdir: String.t(),
              shared_home: String.t(),
              env: %{optional(String.t()) => String.t()},
              granted_env: [String.t()]
            }) :: sandbox_needs() | {:refuse, String.t()}

  @callback materialize_skills(target(), String.t(), map()) :: map()
  @callback credential_ready?(target(), String.t()) :: boolean()
  @callback credential_live?(target(), String.t(), keyword()) :: credential_liveness()
  @doc "Materialize a supported legacy auth link before regular-file readiness is checked."
  @callback materialize_legacy_credential_link(target(), String.t()) ::
              credential_migration_result()
  @callback install_cli_projection(String.t()) :: :ok
  @callback probe_cli(target()) ::
              {:ok, %{bin: String.t(), version: String.t()}}
              | {:error, :not_found | {:exec_failed, String.t()} | launch_refusal()}
  @type failure_context :: %{
          required(:origin) => :turn | :compactor,
          required(:model) => String.t() | nil,
          required(:observed_at) => integer(),
          optional(:stage) => term()
        }
  @type provider_failure_evidence :: %{
          optional(:class) => String.t() | nil,
          optional(:authoritative?) => boolean(),
          optional(:account_quota?) => boolean(),
          optional(:account_wide?) => boolean(),
          optional(:adapter_retry?) => boolean(),
          optional(:reset_at) => integer() | nil
        }

  @doc "Inspect an otherwise-ok ACP prompt reply for a harness-emitted terminal error notice."
  @callback prompt_result_error(map()) :: {:error, term()} | nil
  @doc """
  Name the reason for a failed prompt when the harness sent it as assistant
  text and left only a placeholder in the error. Returns the error to record.
  """
  @callback failed_prompt_reason(term(), [map()]) :: term()
  @doc """
  Interpret the registered provider's terminal error, without changing durable state.

  Every adapter recognises its own provider's "this account has run out" error
  here, and answers it with class `"rate-limit-dead"` and `:account_quota?`
  (or `:authoritative?`, when the error is also typed proof that the whole
  harness is out). That answer is what moves unpinned sessions to another
  account when automatic switching is on; core knows no provider's wording.

    * `:class`: the failure class, when the provider's error settles it.
    * `:account_wide?`: the limit is the plan's rather than one model's, but
      the error does not prove the account has run out.
    * `:adapter_retry?`: the harness already retried the request itself, so
      the message is not sent again on the same account.
    * `:reset_at`: when the provider says the limit ends.

  Return `%{}` for an error that says none of this.
  """
  @callback failure_evidence(term(), failure_context()) :: provider_failure_evidence()
  @callback reset_deadline(term(), integer()) :: integer() | nil
  @doc """
  Whether the harness's answer to loading a conversation means that the
  conversation does not exist, as opposed to any other failure to load it.

  `true` makes Tightbeam start a fresh conversation and hand it the session's
  recent history, so return it only for the harness's own "no such
  conversation" error. A refusal, a timeout or a crash is `false`: the
  conversation may still be there on the next attempt.
  """
  @callback conversation_missing?(term()) :: boolean()
  @doc """
  Whether a prompt was rejected before it ran because its unused conversation
  no longer exists. Tightbeam replaces the conversation and retries the prompt.
  """
  @callback unused_conversation_lost?(term()) :: boolean()
  @optional_callbacks unused_conversation_lost?: 1
  @callback classify_auth_event(map()) :: :terminal | :transient | :unknown
  @callback classify_subagent_event(map()) ::
              {:subagent_start | :subagent_stop, map()} | :skip
  @doc "Fetch one catalog. A positive omission count marks a usable but incomplete listing."
  @callback fetch_catalog(map()) ::
              {:ok, [map()]} | {:ok, [map()], pos_integer()} | {:error, term()}
  @doc """
  List replacements after the held account refuses the recovery model.
  The context supplies the held home, selected CLI and a host-local catalog runner.
  A nil entry asks the harness to choose its own account default.
  """
  @callback recovery_models(map(), String.t()) :: {:ok, [String.t() | nil]} | {:error, term()}
  @optional_callbacks recovery_models: 2

  @doc "Wrap a throwaway recovery invocation using the held login's probe authentication."
  @callback recovery_cli(map(), String.t(), String.t(), String.t()) :: String.t()
  @optional_callbacks recovery_cli: 4

  @doc "Whether a recovery diagnostic positively identifies an expired login."
  @callback recovery_login_expired?(String.t() | nil) :: boolean()
  @optional_callbacks recovery_login_expired?: 1

  @doc "Whether this probe must leave recovery to a real turn at the provider reset."
  @callback recovery_by_reset?(String.t() | nil) :: boolean()
  @optional_callbacks recovery_by_reset?: 1

  @doc """
  Run one small recovery request to `model` with the sign-in in `home`.
  Every registered adapter must implement this operation, including dormant adapters.
  Only a fresh successful provider response establishes recovery; cached capacity
  does not. Negative or inconclusive evidence must retain the hold.
  `target.recovery_context` preserves the held route and gateway configuration for
  adapters delegating to the shared CLI transport.
  """
  @callback recovery_check(map(), String.t(), String.t(), pos_integer()) ::
              {:succeeded, nil} | {:failed | :inconclusive | :uncheckable, String.t()}

  @callback records_tool_calls?() :: boolean()
  @doc "Whether a running turn accepts model tuning without replacing its conversation."
  @callback running_model_tuning_supported?() :: boolean()

  @doc """
  Whether this harness's adapter can steer its running turn, decided from the
  adapter's own `initialize` reply. A supporting harness answers
  `{:supported, protocol}`, where `protocol` builds the request (`request/2`)
  and classifies the reply (`outcome/1`), as `Tightbeam.Harness.SessionSteering`
  does. Any other harness answers `{:unsupported, reason}`, naming the version
  and evidence. Cancel, re-prompt and next-turn delivery are not steering.
  """
  @callback live_steering(map()) :: {:supported, module()} | {:unsupported, String.t()}

  @typedoc """
  What capacity tracking hands an adapter to read one account's usage.

  `account` is the provider account row, `home` the account's credential home on
  the target, and `probe_executable` the Tightbeam CLI on the target for adapters
  that read usage through it.
  """
  @type capacity_request :: %{
          required(:account) => map(),
          required(:home) => String.t(),
          required(:probe_executable) => String.t()
        }
  @type capacity_error :: %{
          required(:code) => String.t(),
          optional(:retry_after_seconds) => pos_integer()
        }
  @typedoc """
  A usage reading is `{:ok, sample}` with `observed_at`, `plan`, `windows`,
  `diagnostics` and `subscription`, each window carrying `id`, `name`,
  `used_percent`, `resets_at` or `reset_after_seconds`, `window_seconds`, `scope`
  (`"account"` or `"model"`) and `model`. A harness with nothing to report
  answers `{:unsupported, reason}`.
  """
  @type capacity_result ::
          {:ok, map()} | {:error, capacity_error()} | {:unsupported, String.t()}

  @doc "Whether this harness reports quota usage. A harness that cannot says so here and in `capacity_usage/2`."
  @callback capacity_reporting?() :: boolean()
  @doc "Read one account's quota usage, or explicitly report that the harness has none."
  @callback capacity_usage(target(), capacity_request()) :: capacity_result()
  @doc "Whether the harness's own command is present on this gateway's host."
  @callback capacity_cli_available?() :: boolean()
  @doc "The command that renews an expired credential after a usage read, when the harness has one."
  @callback capacity_credential_renewal(String.t(), String.t()) :: [String.t()]
  @doc "The exact renewal output lines that may be logged; nothing else a renewal prints is."
  @callback capacity_renewal_diagnostics() :: [String.t()]
  @doc "The shared login a harness already holds on a host, for registration as a provider account."
  @callback capacity_shared_account(target()) ::
              {:ok,
               %{
                 required(:kind) => :subscription | :api_key,
                 required(:login_state) => String.t(),
                 required(:login_reason) => String.t(),
                 required(:signed_in_at) => integer() | nil
               }}
              | :none

  @doc """
  Whether this harness runs only on the gateway's own host. A remote launch of
  a local-only harness is refused through `c:preflight_launch/3` before any
  credential is read. Optional: harnesses run on any host by default.
  """
  @callback local_only?() :: boolean()
  @doc """
  The PATH this harness's rails hooks run with, given the adapter's PATH, when
  its launcher pins a PATH of its own. Optional: hooks run on the adapter's PATH.
  """
  @callback rails_path(String.t()) :: String.t()
  @doc """
  Prepare a home projected for this harness's adapter and return launch options
  it needs from that work. `context` carries `:base_dir`, `:config`, `:rails`,
  `:rails_path` and `:publisher` (the `tightbeam` program that publishes rails).
  Optional: nothing more is done.
  """
  @callback home_projected(String.t(), map()) :: keyword()
  @doc """
  The directory that holds this harness's process identity on a local host,
  given its home. Optional: the host's base directory.
  """
  @callback process_identity_dir(String.t()) :: String.t()
  @doc """
  The credential kind of a harness whose login is not banked in the credential
  store, so its kind cannot be read there. Optional: read from the store.
  """
  @callback fixed_credential_kind() :: :subscription | :api_key
  @doc "The program a harness that is not installed from npm runs, given the gateway config."
  @callback adapter_path(map()) :: String.t()
  @doc """
  The credential provider that holds this harness's credentials for endpoints
  the operator names, when it has such endpoints. A credential named by
  anything other than one of its runtime providers belongs to it.
  Optional: the harness has none.
  """
  @callback named_credential_provider() :: atom()

  @doc "The credential file a harness keeps in its home."
  @spec credential_file(module()) :: String.t()
  @doc "Run `module`'s `c:credential_banked/1`, when it has one."
  def credential_banked(module, dir) do
    Code.ensure_loaded!(module)
    if function_exported?(module, :credential_banked, 1), do: module.credential_banked(dir)
    :ok
  end

  @doc "Whether `module` stages API keys; see `c:api_key_sign_in/3`."
  def api_key_sign_in?(module) do
    Code.ensure_loaded!(module)
    function_exported?(module, :api_key_sign_in, 3)
  end

  @doc "Whether `module` can take its credential from the daemon credentials directory."
  def daemon_credential?(nil), do: false

  def daemon_credential?(module) do
    Code.ensure_loaded!(module)
    function_exported?(module, :daemon_credential, 1)
  end

  @doc "Wire names of the harnesses whose API key is a plan login; see `c:api_key_is_plan?/0`."
  def plan_key_harnesses do
    for module <- known(),
        Code.ensure_loaded!(module),
        function_exported?(module, :api_key_is_plan?, 0) and module.api_key_is_plan?(),
        do: module.wire_name()
  end

  @doc "`module`'s `c:onboard_command_flags/0`, or none."
  def onboard_command_flags(module) do
    Code.ensure_loaded!(module)

    if function_exported?(module, :onboard_command_flags, 0),
      do: module.onboard_command_flags(),
      else: ""
  end

  @doc "Whether `module` treats `event` as ambiguous; see `c:auth_event_needs_confirmation?/1`."
  def auth_event_needs_confirmation?(module, event) do
    Code.ensure_loaded!(module)

    function_exported?(module, :auth_event_needs_confirmation?, 1) and
      module.auth_event_needs_confirmation?(event)
  end

  @doc "How `module` deletes a login with its account; see `c:account_credential_removal/0`."
  def account_credential_removal(module) do
    Code.ensure_loaded!(module)

    if function_exported?(module, :account_credential_removal, 0),
      do: module.account_credential_removal(),
      else: :files
  end

  @doc "Whether `module` runs only on the gateway's host; see `c:local_only?/0`."
  def local_only?(module) do
    Code.ensure_loaded!(module)
    function_exported?(module, :local_only?, 0) and module.local_only?()
  end

  @doc "The PATH `module`'s rails hooks need, or nil; see `c:rails_path/1`."
  def rails_path(module, adapter_path) do
    Code.ensure_loaded!(module)
    if function_exported?(module, :rails_path, 1), do: module.rails_path(adapter_path.())
  end

  @doc "Run `module`'s `c:home_projected/2`, returning its launch options."
  def home_projected(module, home, context) do
    Code.ensure_loaded!(module)

    if function_exported?(module, :home_projected, 2),
      do: module.home_projected(home, context),
      else: []
  end

  @doc "Where `module` keeps its process identity on a local host; see `c:process_identity_dir/1`."
  def process_identity_dir(module, home, default) do
    Code.ensure_loaded!(module)

    if function_exported?(module, :process_identity_dir, 1),
      do: module.process_identity_dir(home),
      else: default
  end

  @doc """
  The credential provider a stored provider name belongs to on `module`: one
  of its runtime providers by name, else its `c:named_credential_provider/0`.
  Returns `{provider, named?}`, or nil when neither applies.
  """
  def stored_credential_provider(module, provider) when is_binary(provider) do
    Code.ensure_loaded!(module)

    case Enum.find(runtime_credential_providers(module), &(Atom.to_string(&1) == provider)) do
      nil ->
        if function_exported?(module, :named_credential_provider, 0),
          do: {module.named_credential_provider(), true}

      known ->
        {known, known == named_provider(module)}
    end
  end

  defp named_provider(module) do
    if function_exported?(module, :named_credential_provider, 0),
      do: module.named_credential_provider()
  end

  @doc "The credential kind `module` fixes, or nil; see `c:fixed_credential_kind/0`."
  def fixed_credential_kind(module) do
    Code.ensure_loaded!(module)
    if function_exported?(module, :fixed_credential_kind, 0), do: module.fixed_credential_kind()
  end

  def credential_file(module) do
    Code.ensure_loaded!(module)

    if function_exported?(module, :credential_file, 0),
      do: module.credential_file(),
      else: raise(ArgumentError, "#{inspect(module)} keeps no credential file in its home")
  end

  @doc "The registered harnesses that report quota usage."
  @spec capacity_modules() :: [module()]
  def capacity_modules, do: Enum.filter(all(), & &1.capacity_reporting?())

  @doc "Read one account's usage through its harness."
  @spec capacity_usage(module(), target(), capacity_request()) :: capacity_result()
  def capacity_usage(module, target, request), do: module.capacity_usage(target, request)

  @doc "Whether the harness's command is present; adapters that install it themselves say so."
  @spec capacity_cli_available?(module()) :: boolean()
  def capacity_cli_available?(module) do
    Code.ensure_loaded!(module)

    if function_exported?(module, :capacity_cli_available?, 0),
      do: module.capacity_cli_available?(),
      else: System.find_executable(module.cli_binary()) != nil
  end

  @doc "Whether a harness supplies a credential-renewal command for capacity reads."
  @spec capacity_credential_renewal?(module()) :: boolean()
  def capacity_credential_renewal?(module) do
    Code.ensure_loaded!(module)
    function_exported?(module, :capacity_credential_renewal, 2)
  end

  @doc "The credential-renewal command a harness supplies for capacity reads, if any."
  @spec capacity_credential_renewal(module(), String.t(), String.t()) :: [String.t()]
  def capacity_credential_renewal(module, executable, home),
    do: module.capacity_credential_renewal(executable, home)

  @doc "The renewal output lines a harness allows to be logged."
  @spec capacity_renewal_diagnostics(module()) :: [String.t()]
  def capacity_renewal_diagnostics(module) do
    Code.ensure_loaded!(module)

    if function_exported?(module, :capacity_renewal_diagnostics, 0),
      do: module.capacity_renewal_diagnostics(),
      else: []
  end

  @doc "The shared account a harness already holds on a host, if it registers one by itself."
  @spec capacity_shared_account(module(), target()) :: {:ok, map()} | :none
  def capacity_shared_account(module, target) do
    if discovers_capacity_shared_account?(module),
      do: module.capacity_shared_account(target),
      else: :none
  end

  @doc false
  def discovers_capacity_shared_account?(module) do
    Code.ensure_loaded?(module) and function_exported?(module, :capacity_shared_account, 1)
  end

  @optional_callbacks legacy_credential_names: 2,
                      adapter_path: 1,
                      local_only?: 0,
                      rails_path: 1,
                      home_projected: 2,
                      process_identity_dir: 1,
                      fixed_credential_kind: 0,
                      named_credential_provider: 0,
                      api_key_sign_in: 3,
                      credential_banked: 1,
                      daemon_credential: 1,
                      api_key_is_plan?: 0,
                      onboard_command_flags: 0,
                      auth_event_needs_confirmation?: 1,
                      account_credential_removal: 0,
                      runtime_credential_providers: 0,
                      persisted_credential_provider: 1,
                      session_adapter_key: 2,
                      adapter_identity_scope: 1,
                      runtime_launch_opts: 3,
                      route_credential_providers: 1,
                      native_shared_login_readiness: 1,
                      historical_credential_provider: 1,
                      route_credential_names: 3,
                      prompt_result_error: 1,
                      failed_prompt_reason: 2,
                      reset_deadline: 2,
                      preflight_launch: 3,
                      check_launch: 3,
                      materialize_legacy_credential_link: 2,
                      records_tool_calls?: 0,
                      running_model_tuning_supported?: 0,
                      capacity_cli_available?: 0,
                      capacity_credential_renewal: 2,
                      capacity_renewal_diagnostics: 0,
                      capacity_shared_account: 1,
                      credential_file: 0,
                      submission_text_limit: 0,
                      session_load_meta: 2,
                      project_session_identity: 3,
                      verify_session_identity_hook: 2

  @spec preflight_launch(module(), target(), String.t(), keyword()) :: preflight_result()
  def preflight_launch(module, target, home, opts) do
    if function_exported?(module, :preflight_launch, 3),
      do: module.preflight_launch(target, home, opts),
      else: {:ok, opts}
  end

  @spec prepare_launch(module(), target(), String.t(), keyword()) :: launch_result()
  def prepare_launch(module, target, home, opts) do
    case module.prepare_launch(target, home, opts) do
      {:ok, plan} when is_list(plan) ->
        {:ok, plan}

      {:error, %{code: code, message: message} = refusal}
      when is_binary(code) and is_binary(message) ->
        {:error, refusal}

      plan when is_list(plan) ->
        {:ok, plan}
    end
  end

  @doc "Check a completed launch plan before the coordinator starts an adapter."
  def check_launch(module, opts, host, run) do
    if function_exported?(module, :check_launch, 3),
      do: module.check_launch(opts, host, run),
      else: {:ok, opts}
  end

  @spec ensure_adapter(module(), target()) :: ensure_result()
  def ensure_adapter(module, target), do: module.ensure_adapter(target)

  @doc "Whether a conversation load failure is the harness saying it has no such conversation."
  @spec conversation_missing?(atom() | String.t(), term()) :: boolean()
  def conversation_missing?(harness, reason),
    do: module!(harness).conversation_missing?(Tightbeam.ErrorDiagnostic.classified(reason))

  @spec unused_conversation_lost?(atom() | String.t(), term()) :: boolean()
  def unused_conversation_lost?(harness, reason) when is_binary(harness),
    do: unused_conversation_lost?(parse!(harness), reason)

  def unused_conversation_lost?(harness, reason) do
    module = harness |> module!() |> Code.ensure_loaded!()

    function_exported?(module, :unused_conversation_lost?, 1) and
      module.unused_conversation_lost?(Tightbeam.ErrorDiagnostic.classified(reason))
  end

  @spec session_load_meta(atom() | module(), map(), binary()) :: map()
  def session_load_meta(harness, session, guidance) do
    module = module!(harness)
    Code.ensure_loaded!(module)

    if function_exported?(module, :session_load_meta, 2),
      do: module.session_load_meta(session, guidance),
      else: module.session_config(session, guidance).meta
  end

  @spec materialize_legacy_credential_link(module(), target(), String.t()) ::
          credential_migration_result()
  def materialize_legacy_credential_link(module, target, home) do
    if function_exported?(module, :materialize_legacy_credential_link, 2),
      do: module.materialize_legacy_credential_link(target, home),
      else: :ok
  end

  @spec probe_cli(module(), target()) :: probe_result()
  def probe_cli(module, target), do: module.probe_cli(target)

  @doc "Resolve the registered receiver's text limit; nil claims no fixed ACP text maximum."
  def submission_text_limit(nil), do: nil

  def submission_text_limit(harness) when is_binary(harness) do
    module =
      Enum.find(known(), &(&1.wire_name() == harness)) ||
        raise ArgumentError, "unknown harness: #{inspect(harness)}"

    submission_text_limit(module)
  end

  def submission_text_limit(harness) when is_atom(harness) do
    module = module!(harness)
    Code.ensure_loaded!(module)

    if function_exported?(module, :submission_text_limit, 0),
      do: module.submission_text_limit(),
      else: nil
  end

  def records_tool_calls?(harness) do
    module = module!(harness)
    Code.ensure_loaded!(module)
    function_exported?(module, :records_tool_calls?, 0) and module.records_tool_calls?()
  end

  @spec running_model_tuning_supported?(atom() | binary()) :: boolean()
  def running_model_tuning_supported?(harness) do
    case Enum.find(known(), fn module ->
           harness in [module, module.id(), module.wire_name()]
         end) do
      nil ->
        false

      module ->
        Code.ensure_loaded!(module)

        function_exported?(module, :running_model_tuning_supported?, 0) and
          module.running_model_tuning_supported?()
    end
  end

  @doc "The harness's steering answer for an adapter's `initialize` reply."
  @spec live_steering(atom(), map()) :: {:supported, module()} | {:unsupported, String.t()}
  def live_steering(harness, initialize), do: module!(harness).live_steering(initialize)

  @callback conformance_vectors() :: %{
              required(String.t()) => [
                %{
                  required(:case) => String.t(),
                  required(:expected) => term(),
                  required(:input) => map(),
                  required(:support) => :supported | {:unsupported, String.t()}
                }
              ]
            }

  @doc "The ordered harness registry. Its order is the product fallback order."
  @spec all() :: [module()]
  def all do
    enabled_dormant = Application.get_env(:tightbeam, :enabled_dormant_harnesses, [])

    @production_registry ++
      Enum.filter(@dormant_registry, &dormant_enabled?(&1, enabled_dormant)) ++
      if(@fixture_harness?, do: [Fixture], else: [])
  end

  defp dormant_enabled?(Tightbeam.Harness.Antigravity, _enabled),
    do: Tightbeam.Harness.Antigravity.configured?()

  defp dormant_enabled?(module, enabled), do: module.id() in enabled

  @doc false
  def npm_adapter?(module), do: module not in @host_programs

  @doc "Whether a harness may be absent from a host without indicating a setup problem."
  @spec optional?(module()) :: boolean()
  def optional?(module), do: module in @optional_harnesses

  @doc """
  Whether a harness has no sign-in of its own and uses the API keys other
  harnesses hold on the host. It never owns a provider's sign-in, and is never
  chosen while a harness that owns one can be.
  """
  @spec borrows_sign_ins?(module()) :: boolean()
  def borrows_sign_ins?(module), do: module in @borrowers

  @doc "The known harnesses with sign-ins of their own, in registry order."
  @spec sign_in_owners() :: [module()]
  def sign_in_owners, do: Enum.reject(known(), &borrows_sign_ins?/1)

  @doc """
  Whether a harness is simply not installed: one that borrows its sign-ins needs
  nothing on a host but its program, so without that there is nothing to report.
  """
  @spec not_installed?(module(), term()) :: boolean()
  def not_installed?(module, {:error, reason}), do: not_installed?(module, reason)

  def not_installed?(module, reason),
    do: borrows_sign_ins?(module) and match?(:not_found, reason)

  @doc "The program a harness that is not installed from npm runs, given the gateway config."
  @spec adapter_path(module(), map()) :: String.t() | nil
  def adapter_path(module, config) do
    Code.ensure_loaded!(module)
    if function_exported?(module, :adapter_path, 1), do: module.adapter_path(config)
  end

  @doc false
  @spec optional_unconfigured?(module(), (atom() -> term())) :: boolean()
  def optional_unconfigured?(module, credential_status) when is_function(credential_status, 1) do
    if optional?(module) do
      Enum.all?(configuration_providers(module), fn provider ->
        credential_status.(provider) == {:needs_onboarding, :missing}
      end)
    else
      false
    end
  end

  defp configuration_providers(module) do
    credential_providers(module)
  end

  @doc "Providers whose credentials control the placement runtime, in lookup order."
  def runtime_credential_providers(module) do
    if Code.ensure_loaded?(module) and
         function_exported?(module, :runtime_credential_providers, 0),
       do: module.runtime_credential_providers(),
       else: [module.credential_provider()]
  end

  @doc "Enabled adapters that use this provider for placement runtime lifecycle."
  def harnesses_for_provider_runtime(provider) do
    Enum.filter(all(), &(provider in runtime_credential_providers(&1)))
  end

  @doc "Resolve a stored credential owner using the harness's retained vocabulary."
  def session_credential_provider(harness, session) do
    with %{provider: provider} <- session,
         module when not is_nil(module) <- registered_module(harness),
         true <- function_exported?(module, :persisted_credential_provider, 1) do
      module.persisted_credential_provider(provider)
    else
      _ -> parse!(harness).credential_provider()
    end
  end

  @doc "Read the credential filenames used by the pre-registry route."
  def legacy_credential_names(provider, model) do
    with module when not is_nil(module) <- Map.get(@provider_modules, provider),
         true <-
           Code.ensure_loaded?(module) and function_exported?(module, :legacy_credential_names, 2) do
      module.legacy_credential_names(provider, model)
    else
      _ -> nil
    end
  end

  @doc """
  The adapter that signs in provider accounts for a credential provider: the
  registered harness that owns its sign-in.
  """
  @spec account_module(atom()) :: module() | nil
  def account_module(provider) when is_atom(provider) do
    Enum.find(sign_in_owners(), &(&1.credential_provider() == provider))
  end

  def account_module(_provider), do: nil

  @doc "Resolve a credential onboarding command, including registered dormant adapters."
  def onboarding_provider(command) do
    Map.get(@onboarding_providers, command) ||
      if @fixture_harness?, do: Fixture.onboarding_provider(command)
  end

  @doc false
  def onboarding_kind("opencode-go-key", "apiKey"), do: {:ok, :api_key}
  def onboarding_kind("opencode-go-key", _kind), do: {:error, :api_key_only}
  def onboarding_kind("named-openai-endpoint", "subscription"), do: {:error, :api_key_only}
  def onboarding_kind("named-openai-endpoint", _kind), do: {:ok, :api_key}
  def onboarding_kind(_ceremony, nil), do: {:ok, :subscription}
  def onboarding_kind(_ceremony, "subscription"), do: {:ok, :subscription}
  def onboarding_kind(_ceremony, "apiKey"), do: {:ok, :api_key}
  def onboarding_kind(_ceremony, _unknown), do: :error

  @doc false
  # The wire still names the login-home source `nativeCli`, as released CLIs send it.
  def onboarding_source(ceremony, phase, :subscription, nil)
      when ceremony in @login_home_ceremonies and phase in ["begin", "finish"],
      do:
        {:error,
         {:credential_source,
          "the tightbeam CLI on this host is older than the gateway; refresh it, then sign in again"}}

  def onboarding_source(_ceremony, _phase, _kind, nil), do: {:ok, :interactive}

  def onboarding_source(ceremony, phase, :subscription, "nativeCli")
      when ceremony in @login_home_ceremonies and phase in ["begin", "finish", "cancel"],
      do: {:ok, :login_home}

  def onboarding_source("opencode-go-key", "begin", _kind, "daemonCredential"),
    do: {:ok, :daemon_credential}

  def onboarding_source(_ceremony, _phase, _kind, "daemonCredential"),
    do:
      {:error,
       {:credential_source, "daemon credential delivery is supported only for opencode-go begin"}}

  def onboarding_source(_ceremony, _phase, _kind, _source),
    do: {:error, :unknown_credential_source}

  @doc "The runtime adapter for a session on the named host."
  def session_adapter_key(module, session),
    do: session_slot_adapter_key(module, session, "shared")

  def session_adapter_key(module, session_key, host),
    do: session_adapter_key(module, %{session_key: session_key, host: host})

  @doc """
  The runtime adapter for a session on one account slot. A session whose archetype
  declares `[sandbox]` always has its own (`Tightbeam.Sandbox`).
  """
  def session_slot_adapter_key(module, session, slot) do
    cond do
      Tightbeam.Archetypes.sandboxed?(session) ->
        Tightbeam.Sandbox.adapter_key(module, slot, session.session_key, session.host)

      slot == "shared" and session_adapter_scope?(module) ->
        module.session_adapter_key(session.session_key, session.host)

      true ->
        {module.id(), slot, session.host}
    end
  end

  @doc "Whether sessions run in dedicated adapters under placement readiness."
  def session_adapter_scope?(harness) do
    module = registered_module(harness) || harness

    is_atom(module) and Code.ensure_loaded?(module) and
      function_exported?(module, :session_adapter_key, 2)
  end

  @doc "Identify the scope of an existing adapter key without rewriting it."
  def adapter_key_scope({harness, identity, _host}) do
    module = if is_atom(harness), do: registered_module(harness)
    sandbox = module && Tightbeam.Sandbox.parse_identity(identity)

    cond do
      sandbox ->
        {:session, elem(sandbox, 1)}

      module && function_exported?(module, :adapter_identity_scope, 1) ->
        module.adapter_identity_scope(identity)

      identity == "shared" ->
        :shared

      true ->
        :none
    end
  end

  def adapter_key_scope(_key), do: :none

  @doc false
  def runtime_launch_opts(module, opts, host, identity) do
    if function_exported?(module, :runtime_launch_opts, 3),
      do: module.runtime_launch_opts(opts, host, identity),
      else: opts
  end

  defp registered_module(harness) when is_binary(harness), do: known_module(harness)

  defp registered_module(harness) do
    case Map.get(@registered_modules, harness) do
      nil -> nil
      module -> Code.ensure_loaded!(module)
    end
  end

  @doc "Credential providers that may own a route on the registered adapter."
  def credential_providers(module, model \\ nil) do
    if Code.ensure_loaded?(module) and function_exported?(module, :route_credential_providers, 1),
      do: module.route_credential_providers(model),
      else: [module.credential_provider()]
  end

  @doc false
  def shared_login_readiness(module, credential_status, result) do
    if function_exported?(module, :native_shared_login_readiness, 1) do
      module.native_shared_login_readiness(result)
    else
      statuses = Enum.map(credential_providers(module), credential_status)

      cond do
        :onboarded in statuses ->
          :ready

        statuses != [] and
            Enum.all?(
              statuses,
              &(&1 in [{:needs_onboarding, :missing}, {:needs_onboarding, :revoked}])
            ) ->
          :unavailable

        true ->
          nil
      end
    end
  end

  @doc "Infer a credential owner from retained adapter and model evidence alone."
  def historical_credential_provider(module, family) do
    if function_exported?(module, :historical_credential_provider, 1) do
      module.historical_credential_provider(family)
    else
      case credential_providers(module) do
        [provider] -> provider
        _ -> nil
      end
    end
  end

  @doc false
  def route_credential_names(module, model, provider, evidence) do
    if function_exported?(module, :route_credential_names, 3),
      do: module.route_credential_names(model, provider, evidence),
      else: {:ok, []}
  end

  @doc "All known harness modules, including dormant entries used by onboarding."
  @spec known() :: [module()]
  def known do
    @production_registry ++ @dormant_registry ++ if(@fixture_harness?, do: [Fixture], else: [])
  end

  @doc "Resolve a retained wire name, including adapters that are currently disabled."
  def known_module(wire_name) when is_binary(wire_name) do
    Enum.find(known(), &(&1.wire_name() == wire_name))
  end

  @doc "Resolve an enabled wire name, ID, or module for a new route."
  @spec enabled_module(term()) :: module() | nil
  def enabled_module(value) when is_binary(value) do
    Enum.find(all(), &(&1.wire_name() == value))
  end

  def enabled_module(value) when is_atom(value) do
    Enum.find(all(), &(&1 == value or &1.id() == value))
  end

  def enabled_module(_value), do: nil

  @doc "Whether a provider's machine-default subscription signs in to a login home."
  def login_home_provider?(provider) do
    Enum.any?(@onboarding_providers, fn {_command, {id, ceremony}} ->
      id == provider and ceremony in @login_home_ceremonies
    end)
  end

  def retired_subscription_catalog?(wire, health) do
    wire == Tightbeam.Harness.Claude.wire_name() and
      health == {:unavailable, :subscription_catalog_unavailable}
  end

  @doc "Whether packaged metadata can fill a missing model entry for compaction."
  def compactor_metadata_fallback?(module), do: module == Tightbeam.Harness.Claude

  @doc "The configured default harness module, or the first registry entry."
  @spec default() :: module()
  def default do
    case Application.get_env(:tightbeam, :default_harness) do
      nil -> hd(all())
      value when is_atom(value) -> module!(value)
      value when is_binary(value) -> parse!(value)
    end
  end

  @doc "Resolve a harness id or module, raising at every unknown boundary."
  @spec module!(atom() | module()) :: module()
  def module!(value) when is_atom(value) do
    Enum.find(known(), &(&1 == value or &1.id() == value)) ||
      raise ArgumentError, "unknown harness: #{inspect(value)}"
  end

  @doc false
  def assess_failure(harness, reason, context) do
    FailureEvidence.assess(failure_adapter(harness), reason, context)
  end

  @doc false
  def legacy_reset_deadline(harness, cause, observed_at) when is_binary(cause) do
    with {:ok, evidence} <-
           cause |> String.split(" reason=", parts: 2) |> List.last() |> JSON.decode() do
      module = failure_adapter(harness)

      deadline =
        if module && function_exported?(module, :reset_deadline, 2) do
          module.reset_deadline(evidence, observed_at)
        end

      # Older model holds can carry typed Claude reset evidence under any harness.
      deadline || Tightbeam.Harness.Claude.reset_deadline(evidence, observed_at)
    else
      _ -> nil
    end
  end

  def legacy_reset_deadline(_harness, _cause, _at), do: nil

  defp failure_adapter(harness) do
    Enum.find(known(), fn module ->
      module == harness or module.id() == harness or module.wire_name() == harness
    end)
  end

  @doc "Serialize the CLI registry for both the live route and the boot cache."
  def cli_registry do
    all()
    |> Enum.map(fn module ->
      projection = module.wire_projection() |> JSON.decode!()

      case Enum.find(@registry_rows, &(&1["id"] == Atom.to_string(module.id()))) do
        %{"providers" => providers} ->
          Map.put(projection, "providers", Enum.map(providers, &Map.delete(&1, "setup")))

        _ ->
          projection
      end
    end)
    |> JSON.encode!()
  end

  @doc "Parse a wire harness name, raising instead of selecting another harness."
  @spec parse!(binary()) :: module()
  def parse!(wire_name) when is_binary(wire_name) do
    enabled_module(wire_name) ||
      raise ArgumentError,
            "unknown harness #{inspect(wire_name)}; expected one of: " <>
              Enum.map_join(all(), ", ", & &1.wire_name())
  end
end
