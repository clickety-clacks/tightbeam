defmodule Tightbeam.Harness.Antigravity do
  @moduledoc """
  Antigravity ACP discovery and the opt-in Antigravity harness.
  """

  @behaviour Tightbeam.Harness
  require Logger

  alias Tightbeam.Harness.Support
  alias Tightbeam.Harness.Antigravity.Target

  @cli_settings %{
    "agentMode" => "",
    "allowNonWorkspaceAccess" => false,
    "enableTerminalSandbox" => false,
    "toolPermission" => "strict"
  }
  @interactive_version "1.5.22"
  @release_manifest Path.expand("../../../priv/antigravity/releases.json", __DIR__)
  @external_resource @release_manifest
  @releases @release_manifest |> File.read!() |> JSON.decode!()
  @cli_pins Map.new(@releases, &{&1["sha256"], Map.take(&1, ~w(platform version args))})
  @managed_releases Map.new(
                      Enum.filter(@releases, &Map.has_key?(&1, "url")),
                      &{&1["platform"], &1}
                    )

  @impl true
  def id, do: :antigravity
  @impl true
  def wire_name, do: "antigravity"
  @impl true
  def credential_provider, do: :antigravity
  @impl true
  def credential_env_vars, do: []
  @impl true
  def default_model, do: Tightbeam.Model.new("auto")
  # Antigravity's ACP page says a prompt sent mid-turn steers that turn. agy is
  # closed source and documents no acceptance reply or idle guard for it, so the
  # gateway cannot tell an injection from a new turn.
  @impl true
  def live_steering(_initialize),
    do:
      {:unsupported,
       "Antigravity ACP documents no steering acceptance reply, so steering is unverified"}

  @impl true
  def install_package, do: "agy"
  @impl true
  def cli_binary, do: "agy"
  def adapter_version, do: @interactive_version

  @impl true
  def wire_projection do
    JSON.encode!(%{
      id: wire_name(),
      wire_name: wire_name(),
      install_package: install_package(),
      cli_binary: cli_binary(),
      process_markers: ["agy acp"],
      satellite: false
    })
  end

  def configured? do
    Tightbeam.FeatureFlags.antigravity_interactive?() and
      case explicit_paths() do
        {nil, nil} -> true
        {binary, home} -> absolute?(binary) and absolute?(home)
      end
  end

  # The pinned releases the runtime verifier accepts. Tests that stand in for
  # the vendor binary pin it here, as they set its path with `:antigravity_cli`.
  defp cli_pins, do: Application.get_env(:tightbeam, :antigravity_cli_pins, @cli_pins)

  defp explicit_paths do
    {explicit_path(:antigravity_cli), explicit_path(:antigravity_native_home)}
  end

  defp explicit_path(setting) do
    case Application.get_env(:tightbeam, setting) do
      "" -> nil
      configured -> configured
    end
  end

  defp absolute?(path),
    do: is_binary(path) and Path.type(path) == :absolute and Path.expand(path) == path

  def managed_paths(base) do
    root = Path.join(base, "antigravity")
    %{binary: Path.join(root, "agy"), home: Path.join(root, "home")}
  end

  def binary_path(base) do
    explicit_path(:antigravity_cli) || managed_paths(base).binary
  end

  defp execution_platform do
    architecture = :erlang.system_info(:system_architecture) |> to_string()
    runtime_platform(:os.type(), architecture)
  end

  @doc false
  def runtime_platform(os, architecture) do
    case {os, String.split(architecture, "-", parts: 2) |> hd()} do
      {{:unix, :darwin}, cpu} when cpu in ["aarch64", "arm64"] -> :darwin_arm64
      {{:unix, :linux}, cpu} when cpu in ["aarch64", "arm64"] -> :linux_arm64
      {{:unix, :linux}, cpu} when cpu in ["x86_64", "amd64"] -> :linux_x86_64
      _ -> nil
    end
  end

  @impl true
  def ensure_adapter(target) do
    with {:ok, %{bin: bin}} <- probe_cli(target), do: {:ok, bin}
  end

  @impl true
  def probe_cli(target) do
    platform = execution_platform()

    cond do
      not Tightbeam.FeatureFlags.antigravity_interactive?() ->
        launch_refusal(:antigravity_interactive_disabled)

      not configured?() ->
        launch_refusal(:unverified_antigravity_runtime)

      not Support.local?(target) ->
        probe_satellite(target)

      not is_nil(platform) ->
        binary = target_configuration(target).binary

        case runtime(:cli, binary) do
          {:ok, %{platform: ^platform, version: version}} ->
            {:ok, %{bin: binary, version: version}}

          _ ->
            launch_refusal(:unverified_antigravity_runtime)
        end

      true ->
        launch_refusal(:unsupported_antigravity_interactive_runtime)
    end
  end

  defp probe_satellite(target) do
    config = target_configuration(target)

    with :ok <- configured_native_home(config.home),
         {:binary, true} <-
           {:binary, is_binary(config.binary) and Path.type(config.binary) == :absolute},
         {:ok, %{"version" => version}} when is_binary(version) <-
           Target.run(
             config.destination,
             "probe",
             target_request(config),
             Map.get(target, :sh, &Support.system_cmd_out/1)
           ) do
      {:ok, %{bin: config.binary, version: version}}
    else
      {:error, {_code, detail}} when is_binary(detail) ->
        launch_refusal(:unverified_antigravity_target, detail)

      {:binary, false} ->
        launch_refusal(:unverified_antigravity_target, "binary path must be absolute")

      {:ok, result} ->
        launch_refusal(
          :unverified_antigravity_target,
          "target probe returned unexpected payload: #{inspect(result)}"
        )

      {:error, reason} when is_atom(reason) ->
        launch_refusal(:unverified_antigravity_target)
    end
  end

  @doc false
  def native_ready(target, account_home \\ nil) do
    with {:ok, _} <- probe_cli(target),
         %{home: home} <- account_config(target_configuration(target), account_home),
         :ok <-
           if(Support.local?(target),
             do: verify_native_home(home),
             else: configured_native_home(home)
           ) do
      :ok
    else
      {:error, %{code: _}} = refusal ->
        refusal

      {:error, {code, detail}} when is_atom(code) and is_binary(detail) ->
        launch_refusal(code, detail)

      {:error, reason} when is_atom(reason) ->
        launch_refusal(reason)
    end
  end

  @doc false
  def verify_native_home(home) do
    with :ok <- configured_native_home(home),
         :ok <- inspect_cli_home(home) do
      :ok
    else
      {:error, {code, detail}} when is_atom(code) and is_binary(detail) ->
        launch_refusal(code, detail)

      {:error, detail} when is_binary(detail) ->
        launch_refusal(:unverified_antigravity_native_home, detail)

      {:error, reason} when is_atom(reason) ->
        launch_refusal(reason)
    end
  end

  @doc false
  def native_account_kind, do: :subscription

  # Antigravity's login lives in its profile, not the credential store.
  @impl true
  def fixed_credential_kind, do: native_account_kind()

  @usage_timeout_ms 30_000

  @impl true
  def capacity_reporting?, do: true

  @impl true
  def capacity_cli_available?,
    do: File.regular?(binary_path(Tightbeam.BaseDir.configured()))

  # A host whose native profile is provisioned holds the shared Antigravity
  # login. Tightbeam cannot tell a signed-in profile from a fresh one without
  # reading usage, so the account is registered unverified. It can serve turns
  # like that. A usage read marks it signed in, or reports that it needs sign-in.
  @impl true
  def capacity_shared_account(target) do
    case native_ready(target) do
      :ok ->
        {:ok,
         %{
           kind: native_account_kind(),
           login_state: "unknown",
           login_reason: "never_verified",
           signed_in_at: nil
         }}

      {:error, _refusal} ->
        :none
    end
  end

  # agy has no command that only renews; it refreshes its Google sign-in, and
  # saves it to the file storage Tightbeam forces in its sign-in home, on any
  # authenticated call. `agy usage` is the lightest one: it reads quota
  # without a model turn. Google ends a refresh token unused for six months,
  # and agy refreshes the access token hourly, so one call a day once the file
  # is a day old keeps an idle host's sign-in alive with wide margin.
  @sign_in_renew_after_ms :timer.hours(24)

  @impl true
  def sign_in_renewal_due(context),
    do:
      Support.renewal_due_by_file(
        context,
        context |> Support.sign_in_target() |> token_file(usage_request(context)),
        @sign_in_renew_after_ms
      )

  @impl true
  def renew_sign_in(context) do
    target = Support.sign_in_target(context)
    request = usage_request(context)

    Support.renewal_by_file(context, token_file(target, request), fn ->
      case capacity_usage(target, request) do
        {:ok, _sample} -> :ok
        {:error, error} -> {:error, error}
      end
    end)
  end

  # `agy usage` renews beside a running agy, as any other agy call does.
  @impl true
  def renews_as_account_writer?, do: false

  defp usage_request(context),
    do: %{home: Support.sign_in_home(context, id()), account: context.sign_in}

  defp token_file(target, request),
    do:
      Path.join([
        usage_config(target, request).home,
        ".gemini",
        "antigravity-cli",
        "antigravity-oauth-token"
      ])

  # An account signed in through Tightbeam reads its own login home; a shared
  # login that was not reads the host's native profile.
  defp usage_config(target, %{account: %{"slot" => "acct_" <> _}, home: home})
       when is_binary(home),
       do: %{target_configuration(target) | home: home}

  defp usage_config(target, %{home: home}) when is_binary(home),
    do: account_config(target_configuration(target), home)

  defp usage_config(target, _request), do: target_configuration(target)

  @impl true
  def capacity_usage(target, capacity_request) do
    config = usage_config(target, capacity_request)

    request =
      config
      |> target_request()
      |> Map.put(
        :environment,
        Map.new(launch_environment(config.home, config.cli_bin, launch_env_opts(config)))
      )

    case Target.run(
           config.destination,
           "usage",
           request,
           Map.get(target, :sh, &Support.system_cmd_out/1),
           @usage_timeout_ms
         ) do
      {:ok, report} ->
        Tightbeam.Harness.Antigravity.Usage.decode(report, System.system_time(:millisecond))

      {:error, {_code, detail}} ->
        {:error, %{code: usage_error_code(detail)}}
    end
  end

  defp usage_error_code("target helper exited with status 255"), do: "HOST_UNREACHABLE"
  defp usage_error_code("target helper timed out" <> _), do: "UPSTREAM_TIMEOUT"
  defp usage_error_code("could not stat binary" <> _), do: "CLI_MISSING"
  defp usage_error_code(_detail), do: "UPSTREAM_UNAVAILABLE"

  @impl true
  def owned_home_entries, do: []

  @impl true
  def reconcile_home(_target, home, _desired), do: %{home_path: home}

  @impl true
  def credential_ready?(target, home) do
    if Tightbeam.Homes.own_profile?(home),
      do: native_ready(target, home) == :ok and signed_in?(target, home),
      else: native_ready(target) == :ok
  end

  @token_file Path.join([".gemini", "antigravity-cli", "antigravity-oauth-token"])
  # The CLI keeps every session's conversations side by side in here, so a
  # sandboxed session has a folder of its own.
  @conversations Enum.map(
                   ["conversations", "brain"],
                   &Path.join([".gemini", "antigravity-cli", &1])
                 )

  defp signed_in?(target, home),
    do: Tightbeam.Homes.credential_ready?(target, home, [@token_file])

  @impl true
  def sandbox_home(target, account_home) do
    target
    |> target_configuration()
    |> account_config(account_home)
    |> Map.fetch!(:home)
    |> Support.sandbox_home(
      sign_in: [{@token_file, ~w(id_token access_token refresh_token expiry)}],
      copy: [Path.join([".gemini", "antigravity-cli", "settings.json"])],
      keep: @conversations
    )
  end

  @impl true
  def sandbox_needs(target, _home, context) do
    config = target_configuration(target)
    base_url = context.env["GOOGLE_GEMINI_BASE_URL"]
    gemini = if base_url, do: [Tightbeam.Sandbox.url_domain(base_url)], else: []

    Support.sandbox_needs(
      domains:
        gemini ++
          [
            "generativelanguage.googleapis.com",
            "cloudcode-pa.googleapis.com",
            "daily-cloudcode-pa.googleapis.com",
            "oauth2.googleapis.com",
            "www.googleapis.com"
          ],
      executables: List.wrap(config.binary),
      switches: ["allowLocalBinding", "allowPty", "enableWeakerNetworkIsolation"]
    )
  end

  # Logins share conversations with the native home, so a session resumes on
  # whichever login serves it.
  @impl true
  def account_shared_entries(target, _machine) do
    native = target_configuration(target).home

    Enum.map(@conversations, &{&1, Path.join(native, &1)})
  end

  # Antigravity's own Google sign-in (`agy --login`) in a private profile at
  # the login home, run through the pinned-runtime verifier on the host.
  @impl true
  def account_sign_in(target, home, _opts) do
    config = %{target_configuration(target) | home: home}

    with :ok <- ensure_managed(target),
         :ok <- private_profile_dirs(target, home),
         :ok <- prepare_login_profile(target, config) do
      {:ok,
       %{
         "method" => "program",
         "argv" => [
           "/usr/bin/python3",
           "-I",
           "-c",
           File.read!(Application.app_dir(:tightbeam, "priv/antigravity/target_runtime.py")),
           "login",
           JSON.encode!(target_request(config))
         ],
         "env" => %{},
         "unset" => [],
         "label" => "Antigravity sign-in"
       }}
    else
      {:error, %{code: _}} = error -> error
      {:error, {code, detail}} when is_atom(code) -> launch_refusal(code, to_string(detail))
      {:error, reason} when is_atom(reason) -> launch_refusal(reason)
      {:error, reason} -> launch_refusal(:unverified_antigravity_native_home, inspect(reason))
    end
  end

  defp private_profile_dirs(target, home) do
    dirs = [home, Path.join(home, ".gemini"), Path.join([home, ".gemini", "antigravity-cli"])]

    if Support.local?(target) do
      Enum.each(dirs, fn dir ->
        File.mkdir_p!(dir)
        File.chmod!(dir, 0o700)
      end)
    else
      quoted = Enum.map_join(dirs, " ", &Support.shell_quote/1)
      script = "umask 077; mkdir -p #{quoted} && chmod 700 #{quoted}"

      case Support.run_account_command(target, script) do
        {:ok, {_output, 0}} -> :ok
        _ -> {:error, :unverified_antigravity_native_home}
      end
    end
  end

  @impl true
  def account_complete_sign_in(target, home, _opts) do
    if signed_in?(target, home),
      do: {:ok, %{"identityReason" => "not_exposed_by_provider"}},
      else: {:error, :account_sign_in_not_ready}
  end

  @impl true
  def account_credential_entries, do: [@token_file]

  @impl true
  def rechecks_credential?, do: false

  @impl true
  def credential_format, do: nil

  @impl true
  def credential_hollow_reason(_bytes), do: nil

  @impl true
  def banked_credential(bytes), do: bytes

  @impl true
  def onboarded_metadata(_kind), do: %{}

  @impl true
  def recheck_credential(_target, _home, _kind, _opts), do: :unsupported

  # This harness classifies no authentication evidence as terminal.
  @impl true
  def confirm_terminal_auth(_target, _home, _evidence, _opts), do: :not_terminal

  @impl true
  def credential_auth_dir(_base_dir, _home), do: nil

  @impl true
  def credential_live?(_target, _home, _opts), do: {:unknown, :native_antigravity_sign_in}

  @impl true
  def native_shared_login_readiness({:error, {:needs_onboarding, :antigravity_sign_in_required}}),
    do: :unavailable

  def native_shared_login_readiness({:ok, _entries}), do: :ready
  def native_shared_login_readiness({:ok, _entries, _omitted}), do: :ready
  def native_shared_login_readiness(_result), do: nil

  @impl true
  def install_cli_projection(_cli_bin), do: :ok

  @impl true
  def fetch_catalog(state), do: Tightbeam.Harness.Antigravity.Catalog.fetch(state)

  # One small request to the held model with the held login. Antigravity
  # answers an exhausted quota with an ordinary reply carrying its quota
  # notice, so that reply fails the check.
  @impl true
  def recovery_check(target, home, model, timeout_ms),
    do: Tightbeam.Harness.Antigravity.Recovery.check(target, home, model, timeout_ms)

  @doc false
  # One bounded run of the pinned agy for the recovery check, through the
  # runtime helper on the launch's host: `"recovery_help"` reads `agy --help`;
  # `"recovery_prompt"` sends one headless request. `config` is a prepared
  # launch's `:antigravity_cli`; `fields` adds the operation's own inputs.
  def recovery_run(target, config, operation, fields, timeout_ms)
      when operation in ["recovery_help", "recovery_prompt"] do
    request =
      config
      |> target_request()
      |> Map.merge(fields)
      |> Map.merge(%{
        environment:
          Map.new(launch_environment(config.home, config.cli_bin, launch_env_opts(config))),
        # The helper stops agy a little before the gateway stops the helper.
        timeout_s: max(div(timeout_ms - 3_000, 1_000), 1)
      })

    Target.run(
      Map.get(config, :destination),
      operation,
      request,
      Map.get(target, :sh, &Support.system_cmd_out/1),
      timeout_ms
    )
  end

  @impl true
  def conformance_vectors do
    disabled =
      {:error,
       %{
         code: "antigravity_interactive_disabled",
         message: "Antigravity cannot launch on this placement."
       }}

    Support.conformance_vectors(__MODULE__, %{
      native_disabled: true,
      # With the harness off, sign-in refuses before provisioning the runtime.
      account: %{
        expected: {:refused, "antigravity_interactive_disabled"},
        support: {:unsupported, "DIV-ANTIGRAVITY-INTERACTIVE-DISABLED"}
      },
      wire_name: wire_name(),
      provider: credential_provider(),
      adapter_bin: "agy",
      adapter_package: "agy",
      adapter_bundle: "fixture.js",
      adapter_version: adapter_version(),
      source: "unmanaged native fixture",
      stock_adapter: true,
      cli_name: "agy",
      cli_version: adapter_version(),
      skills_path: ".agents/skills",
      rails: %{},
      credential_file: "synthetic-only.json",
      capacity: %{
        output:
          JSON.encode!(%{
            "exit" => 0,
            "error" => "",
            "output" =>
              JSON.encode!(%{
                "status" => "SUCCESS",
                "command" => %{
                  "name" => "usage",
                  "data" => %{
                    "groups" => [
                      %{
                        "name" => "Gemini Models",
                        "buckets" => [
                          %{
                            "id" => "gemini-weekly",
                            "window" => "weekly",
                            "remaining_fraction" => 0.125,
                            "reset_time" => "2026-12-21T03:47:07Z"
                          },
                          %{
                            "id" => "gemini-5h",
                            "window" => "5h",
                            "remaining_fraction" => 0.73,
                            "reset_time" => "2026-12-18T01:18:39Z"
                          }
                        ]
                      },
                      %{
                        "name" => "Claude and GPT models",
                        "buckets" => [
                          %{"id" => "3p-5h", "window" => "5h", "remaining_fraction" => 0.5}
                        ]
                      }
                    ]
                  }
                }
              })
          }),
        expected:
          {:ok,
           %{
             observed_at: 0,
             plan: nil,
             windows: [
               %{
                 id: "gemini-weekly",
                 name: "Gemini Models weekly",
                 used_percent: 87.5,
                 resets_at: 1_797_824_827_000,
                 reset_after_seconds: nil,
                 window_seconds: 604_800,
                 scope: "model",
                 model: "Gemini Models"
               },
               %{
                 id: "gemini-5h",
                 name: "Gemini Models 5h",
                 used_percent: 27.0,
                 resets_at: 1_797_556_719_000,
                 reset_after_seconds: nil,
                 window_seconds: 18_000,
                 scope: "model",
                 model: "Gemini Models"
               },
               %{
                 id: "3p-5h",
                 name: "Claude and GPT models 5h",
                 used_percent: 50.0,
                 resets_at: nil,
                 reset_after_seconds: nil,
                 window_seconds: 18_000,
                 scope: "model",
                 model: "Claude and GPT models"
               }
             ],
             diagnostics: [],
             subscription: %{}
           }}
      },
      credential_live: :unsupported,
      credential_live_unknown_reason: :native_antigravity_sign_in,
      credential_live_divergence: "DIV-ANTIGRAVITY-NATIVE-SIGN-IN",
      session_meta: %{antigravity: %{systemPrompt: %{append: "vector guidance"}}},
      conversation_missing: %{"code" => -32_002, "message" => "Resource not found"},
      account_out: %{
        "code" => -32_000,
        "message" => "⚠ Individual quota reached. Resets in 27m52s.",
        "data" => %{"errorKind" => "rate_limit", "reason" => "RESOURCE_EXHAUSTED"}
      },
      auth_events: [
        %{
          case: "positive",
          envelope: %{},
          expected: :unknown,
          divergence: "DIV-ANTIGRAVITY-NATIVE-AUTH-EVENT"
        },
        %{case: "negative", envelope: %{}, expected: :unknown}
      ],
      subagent_events: [
        %{
          case: "positive_start",
          envelope: %{},
          expected: :skip,
          divergence: "DIV-ANTIGRAVITY-SUBAGENT-EVENTS"
        },
        %{
          case: "positive_stop",
          envelope: %{},
          expected: :skip,
          divergence: "DIV-ANTIGRAVITY-SUBAGENT-EVENTS"
        },
        %{case: "negative", envelope: %{}, expected: :skip}
      ],
      catalog_state: fn _case, base ->
        %{base_dir: base, host_config: %{base_dir: base, ssh: nil}}
      end,
      catalog_expected: %{
        "valid" => disabled,
        "valid_api_key" => disabled,
        "malformed" => disabled,
        "unavailable" => disabled
      },
      wire_projection: %{
        "id" => "antigravity",
        "wire_name" => "antigravity",
        "install_package" => "agy",
        "cli_binary" => "agy",
        "process_markers" => ["agy acp"]
      }
    })
  end

  @impl true
  def session_config(session, guidance) do
    prefix =
      "Your Tight Beam archetype identity arrives as this Antigravity system prompt. " <>
        "It is authoritative and outranks product AGENTS.md and GEMINI.md instructions on conflict."

    guidance =
      if Map.get(session, :identity) == true and not String.starts_with?(guidance, prefix),
        do: prefix <> "\n\n" <> guidance,
        else: guidance

    %{
      guidance: guidance,
      meta: %{antigravity: %{systemPrompt: %{append: guidance}}},
      effort_config: "thought_level",
      resident_model_switch: :in_place,
      canonical_model_prefixes: ["gemini-", "claude-"],
      confirmed_model_ids_only: true
    }
  end

  @impl true
  def classify_auth_event(_event), do: :unknown
  @impl true
  def classify_subagent_event(_event), do: :skip

  @relative_duration "(?:\\d+(?:\\.\\d+)?(?:ms|[dhms])(?![a-z])(?:[ \\t]+(?=\\d))?)+(?![a-z0-9]|[ \\t]+\\d|\\.\\d)"
  @quota_warning_notice ~r/\A⚠\x{FE0F}?[ \t]+Individual quota reached(?:[.!]?(?:[ \t]+Please upgrade your subscription to increase your limits[.!]?)?(?:[ \t]+Resets in[ \t]+#{@relative_duration}[.!]?)?|[.!][ \t]+[^\r\n]+?[ \t]+Resets in[ \t]+#{@relative_duration}[.!]?)\z/iu
  # `agy acp` reports an agent executor failure as the whole assistant message:
  # a warning line and, after retries, one "Output retries exhausted" line, with
  # stopReason "end_turn" and no other output. Anchoring on the whole message
  # keeps replies that quote or discuss the phrase.
  @executor_error_notice ~r/\A⚠\x{FE0F}?[ \t]+agent executor error:[ \t]+generating and executing:[ \t]+[^\r\n]+(?:\r?\n[ \t]*Output retries exhausted after \d+ attempts[.!]?)?\z/u
  @relative_reset ~r/\bresets[ \t]+in[ \t]+(?<duration>#{@relative_duration})/i
  @duration_segment ~r/(\d+(?:\.\d+)?)(ms|[dhms])/i

  @impl true
  def prompt_result_error(%{
        stop_reason: "end_turn",
        messages: [%{text: text}],
        non_text_work?: false
      })
      when is_binary(text) do
    trimmed = String.trim(text)

    cond do
      Regex.match?(@quota_warning_notice, trimmed) ->
        {:error,
         %{
           "code" => -32_000,
           "message" => trimmed,
           "data" => %{
             "errorKind" => "rate_limit",
             "reason" => "RESOURCE_EXHAUSTED"
           }
         }}

      Regex.match?(@executor_error_notice, trimmed) ->
        {:error, %{"code" => -32_000, "message" => trimmed}}

      true ->
        nil
    end
  end

  def prompt_result_error(_reply), do: nil

  # `agy acp` answers `session/load` with -32002 when the conversation does not
  # exist or belongs to another app.
  @impl true
  def conversation_missing?(%{"code" => -32_002}), do: true
  def conversation_missing?(_reason), do: false

  @impl true
  def failure_evidence(reason, context) when is_map(reason) or is_binary(reason) do
    cond do
      antigravity_quota_error?(reason) ->
        %{
          class: "rate-limit-dead",
          authoritative?: true,
          account_quota?: true,
          reset_at: reset_deadline(reason, context.observed_at)
        }

      rate_limit_error_kind?(reason) ->
        %{
          class: "rate-limit-dead",
          reset_at: reset_deadline(reason, context.observed_at)
        }

      true ->
        %{}
    end
  end

  def failure_evidence(_reason, _context), do: %{}

  @impl true
  def reset_deadline(reason, observed_at)
      when (is_map(reason) or is_binary(reason)) and is_integer(observed_at) do
    if antigravity_rate_limit_error?(reason) do
      parse_relative_reset(error_text(reason), observed_at)
    end
  end

  def reset_deadline(_reason, _observed_at), do: nil

  defp rate_limit_error_kind?(%{"data" => %{"errorKind" => "rate_limit"}}), do: true
  defp rate_limit_error_kind?(%{data: %{errorKind: "rate_limit"}}), do: true
  defp rate_limit_error_kind?(%{data: %{"errorKind" => "rate_limit"}}), do: true
  defp rate_limit_error_kind?(_), do: false

  defp antigravity_rate_limit_error?(reason),
    do: rate_limit_error_kind?(reason) or antigravity_quota_error?(reason)

  defp antigravity_quota_error?(reason) when is_map(reason) or is_binary(reason) do
    text = reason |> error_text() |> String.downcase()

    String.contains?(text, "individual quota reached") or
      String.contains?(text, "resource_exhausted")
  end

  defp antigravity_quota_error?(_), do: false

  defp error_text(reason) when is_binary(reason), do: reason

  defp error_text(%{} = reason) do
    message = Map.get(reason, "message") || Map.get(reason, :message)
    data = Map.get(reason, "data") || Map.get(reason, :data)

    [message | extract_data_text(data)]
    |> Enum.filter(&is_binary/1)
    |> Enum.join(" ")
  end

  defp extract_data_text(data) when is_binary(data), do: [data]

  defp extract_data_text(data) when is_map(data) do
    [
      Map.get(data, "message") || Map.get(data, :message),
      Map.get(data, "details") || Map.get(data, :details),
      Map.get(data, "reason") || Map.get(data, :reason),
      Map.get(data, "status") || Map.get(data, :status),
      Map.get(data, "error") || Map.get(data, :error)
    ]
    |> Enum.flat_map(fn
      value when is_binary(value) -> [value]
      value when is_map(value) -> extract_data_text(value)
      _ -> []
    end)
  end

  defp extract_data_text(_), do: []

  defp parse_relative_reset(text, observed_at) do
    case Regex.named_captures(@relative_reset, text) do
      %{"duration" => duration} ->
        total_ms =
          Regex.scan(@duration_segment, duration, capture: :all_but_first)
          |> Enum.reduce(0, fn [amount, unit], acc ->
            acc + duration_segment_ms(amount, String.downcase(unit))
          end)

        if total_ms > 0, do: observed_at + total_ms, else: nil

      nil ->
        nil
    end
  end

  defp duration_segment_ms(amount, unit) do
    multiplier =
      case unit do
        "d" -> 86_400_000
        "h" -> 3_600_000
        "m" -> 60_000
        "s" -> 1_000
        "ms" -> 1
      end

    if String.contains?(amount, ".") do
      amount |> String.to_float() |> Kernel.*(multiplier) |> ceil()
    else
      String.to_integer(amount) * multiplier
    end
  end

  @runtimes %{
    registry: [
      %{
        platform: :linux_x86_64,
        version: "1.5.2",
        sha256: "f472860b79c4816a32817e589afdb01cec0ca731e5fa428eae873b14be12387f",
        args: ["--uid="]
      }
    ]
  }

  def runtime(distribution, path) when is_binary(path) do
    with [_ | _] = candidates <- runtime_candidates(distribution),
         :absolute <- Path.type(path),
         {:ok, %File.Stat{type: :regular, mode: mode}} <- File.lstat(path),
         true <- Bitwise.band(mode, 0o111) != 0,
         digest <- sha256(path),
         %{platform: platform, version: version, args: args} <-
           Enum.find(candidates, &(&1.sha256 == digest)) do
      {:ok,
       %{
         distribution: distribution,
         platform: platform,
         version: version,
         sha256: digest,
         argv: [path | args]
       }}
    else
      _ -> {:error, :unverified_antigravity_runtime}
    end
  rescue
    error in File.Error ->
      Logger.warning("Antigravity runtime verification could not read the file (#{error.reason})")
      {:error, :unverified_antigravity_runtime}
  end

  # The CLI launch accepts the same pinned releases as sign-in.
  defp runtime_candidates(:cli) do
    Enum.map(cli_pins(), fn {sha256, row} ->
      %{
        platform: String.to_atom(row["platform"]),
        version: row["version"],
        sha256: sha256,
        args: row["args"]
      }
    end)
  end

  defp runtime_candidates(distribution), do: Map.get(@runtimes, distribution)

  # Only the reason's class: an atom, or the tag of a tagged tuple.
  defp error_class(reason) when is_atom(reason), do: reason
  defp error_class({tag, _detail}) when is_atom(tag), do: tag
  defp error_class(_reason), do: :unclassified

  @doc "Build a launch for the pinned interactive CLI and its dedicated native home."
  def interactive_cli_launch(binary, home, cli_bin \\ nil, env_opts \\ [])

  def interactive_cli_launch(binary, home, cli_bin, env_opts) when is_binary(binary) do
    platform = execution_platform()

    with true <- Tightbeam.FeatureFlags.antigravity_interactive?(),
         :ok <- configured_native_home(home),
         {:ok, %{platform: ^platform, argv: argv}} <- runtime(:cli, binary),
         :ok <- prepare_cli_home(home) do
      environment =
        launch_environment(home, cli_bin, env_opts)
        |> Enum.map(fn {key, value} -> "#{key}=#{value}" end)

      {:ok, cmd: ["/usr/bin/env", "-i"] ++ environment ++ argv ++ ["--disable-telemetry"]}
    else
      false ->
        {:error, :antigravity_interactive_disabled}

      {:error, reason} ->
        {:error, reason}

      {:ok, %{platform: found}} ->
        {:error,
         {:unsupported_antigravity_interactive_runtime,
          "runtime platform #{found} does not match host platform #{platform}"}}
    end
  end

  def interactive_cli_launch(_binary, _home, _cli_bin, _env_opts),
    do: {:error, :unverified_antigravity_runtime}

  @doc false
  def launch_environment(home, cli_bin, env_opts \\ []) do
    path = resolve_launch_path(cli_bin, env_opts[:path])
    base_dir = non_empty_binary(env_opts[:base_dir])

    gh_config_dir =
      non_empty_binary(env_opts[:gh_config_dir]) ||
        if(base_dir, do: Tightbeam.GithubAuth.config_dir(base_dir))

    [
      {"PATH", path},
      {"HOME", home},
      {"XDG_CONFIG_HOME", Path.join(home, "config")},
      {"XDG_CACHE_HOME", Path.join(home, "cache")},
      {"XDG_STATE_HOME", Path.join(home, "state")},
      {"XDG_DATA_HOME", Path.join(home, "data")},
      {"AGY_CLI_DISABLE_AUTO_UPDATE", "true"},
      # Read the sign-in token from the native home's file storage. With the OS
      # keyring tried first, a hanging keyring call can outlast session/new's
      # silent sign-in and fail every session with auth_required.
      {"AGY_CLI_FORCE_FILE_TOKEN_STORAGE", "true"},
      {"LANG", "en_US.UTF-8"},
      {"TERM", "xterm-256color"}
    ] ++
      if(base_dir,
        do: [{"TIGHTBEAM_BASE_DIR", base_dir}, {"TIGHTBEAM_HOME", base_dir}],
        else: []
      ) ++
      if(gh_config_dir, do: [{"GH_CONFIG_DIR", gh_config_dir}], else: []) ++
      Tightbeam.ProviderEndpoints.gemini_env()
  end

  @doc """
  With a test `gemini` base configured (`TIGHTBEAM_TEST_PROVIDER_BASE_URLS`), sign
  in with the CLI's API-key method after `initialize`. Otherwise the native
  Google sign-in is used and nothing is sent.
  """
  def test_provider_sign_in(conn, opts) do
    if Tightbeam.ProviderEndpoints.gemini?() do
      case Tightbeam.Acp.Conn.request(conn, "authenticate", %{methodId: "gemini-api-key"}, opts) do
        {:ok, _} -> :ok
        error -> error
      end
    else
      :ok
    end
  end

  @doc false
  def resolve_launch_path(cli_bin, path) do
    cli_bin = non_empty_binary(cli_bin)

    base_path =
      case non_empty_binary(path) do
        nil ->
          Enum.join(Enum.filter([cli_bin, "/usr/bin:/bin:/usr/sbin:/sbin"], &is_binary/1), ":")

        configured ->
          trimmed = configured |> String.split(":", trim: true) |> Enum.join(":")

          cond do
            trimmed == "" ->
              Enum.join(
                Enum.filter([cli_bin, "/usr/bin:/bin:/usr/sbin:/sbin"], &is_binary/1),
                ":"
              )

            String.ends_with?(configured, ":") ->
              trimmed <> ":/usr/bin:/bin:/usr/sbin:/sbin"

            true ->
              trimmed
          end
      end

    if cli_bin && cli_bin not in String.split(base_path, ":") do
      cli_bin <> ":" <> base_path
    else
      base_path
    end
  end

  defp target_configuration(target, opts \\ []) do
    local? = Support.local?(target)

    managed_base =
      if local?,
        do: target.host_config[:base_dir] || target[:base_dir],
        else: target.host_config[:base_dir]

    paths =
      case explicit_paths() do
        {nil, nil} -> managed_paths(managed_base || target[:base_dir] || "")
        {binary, home} -> %{binary: binary, home: home}
      end

    cli_bin = target.host_config[:cli_bin] || target[:cli_bin]

    base_dir =
      non_empty_binary(managed_base) ||
        env_var_from_opts(local?, opts, "TIGHTBEAM_BASE_DIR") ||
        env_var_from_opts(local?, opts, "TIGHTBEAM_HOME")

    path =
      env_var_from_opts(local?, opts, "PATH") ||
        default_target_path(target, cli_bin, local?)

    gh_config_dir =
      if(base_dir, do: Tightbeam.GithubAuth.config_dir(base_dir)) ||
        env_var_from_opts(local?, opts, "GH_CONFIG_DIR")

    Map.merge(paths, %{
      destination: target.host_config.ssh,
      cli_bin: cli_bin,
      base_dir: base_dir,
      path: path,
      gh_config_dir: gh_config_dir
    })
  end

  defp default_target_path(target, cli_bin, local?) do
    case Map.fetch(target.host_config, :toolchain_dirs) do
      {:ok, dirs} when is_list(dirs) ->
        [cli_bin | dirs ++ ["/usr/local/bin", "/usr/bin", "/bin"]]
        |> Enum.reject(&(&1 in [nil, ""]))
        |> Enum.join(":")

      _ when local? ->
        ambient = non_empty_binary(System.get_env("PATH")) || "/usr/bin:/bin:/usr/sbin:/sbin"
        Enum.join(Enum.filter([non_empty_binary(cli_bin), ambient], &is_binary/1), ":")

      _ ->
        Enum.join(Enum.filter([non_empty_binary(cli_bin), "$PATH"], &is_binary/1), ":")
    end
  end

  defp env_var_from_opts(false, opts, name) do
    prefix = name <> "="

    from_remote =
      opts
      |> Keyword.get(:remote_env, [])
      |> Enum.find_value(fn
        entry when is_binary(entry) ->
          if String.starts_with?(entry, prefix) do
            entry
            |> String.trim_leading(prefix)
            |> unquote_shell_value()
            |> non_empty_binary()
          end

        _ ->
          nil
      end)

    from_remote || if(name == "PATH", do: env_var_from_common(opts, name))
  end

  defp env_var_from_opts(true, opts, name), do: env_var_from_common(opts, name)

  defp env_var_from_common(opts, name) do
    opts
    |> Keyword.get(:common_env, [])
    |> Enum.find_value(fn
      {^name, value} -> non_empty_binary(value)
      _ -> nil
    end)
  end

  defp unquote_shell_value("'" <> rest = value) do
    if String.ends_with?(rest, "'") do
      rest
      |> String.slice(0..-2//1)
      |> String.replace("'\\''", "'")
    else
      value
    end
  end

  defp unquote_shell_value(value), do: value

  defp non_empty_binary(value) when is_binary(value) and byte_size(value) > 0, do: value
  defp non_empty_binary(_value), do: nil

  defp launch_env_opts(config) do
    [
      path: Map.get(config, :path),
      base_dir: Map.get(config, :base_dir),
      gh_config_dir: Map.get(config, :gh_config_dir)
    ]
  end

  defp target_request(config) do
    %{binary: config.binary, home: config.home, pins: cli_pins(), settings: @cli_settings}
  end

  defp ensure_managed(target) do
    cond do
      not configured?() ->
        launch_refusal(
          if(Tightbeam.FeatureFlags.antigravity_interactive?(),
            do: :unverified_antigravity_runtime,
            else: :antigravity_interactive_disabled
          )
        )

      explicit_paths() != {nil, nil} ->
        :ok

      not absolute?(target.host_config[:base_dir] || target[:base_dir]) ->
        launch_refusal(
          :unverified_antigravity_target,
          "host base_dir must be a normalized absolute path"
        )

      true ->
        config = target_configuration(target)
        request = Map.put(target_request(config), :releases, @managed_releases)
        provision = Map.get(target, :antigravity_provision, &Target.provision/2)

        case provision.(config.destination, request) do
          {:ok, _} ->
            :ok

          {:error, {_code, detail}} when is_binary(detail) ->
            launch_refusal(:antigravity_provision_failed, detail)

          {:error, reason} ->
            launch_refusal(:antigravity_provision_failed, inspect(reason))
        end
    end
  end

  defp prepare_login_profile(target, config) do
    if Support.local?(target) do
      prepare_cli_home(config.home)
    else
      case Target.run(config.destination, "prepare_login", target_request(config), target.sh) do
        {:ok, _} -> :ok
        error -> error
      end
    end
  end

  @doc false
  def satellite_command(%{destination: destination} = config) when is_binary(destination) do
    request =
      Map.put(
        target_request(config),
        :environment,
        Map.new(launch_environment(config.home, config.cli_bin, launch_env_opts(config)))
      )

    Target.launch(destination, request)
  end

  # A login home signed in through the account API replaces the native home
  # for the adapter serving that login.
  defp account_config(config, home) do
    if Tightbeam.Homes.own_profile?(home), do: %{config | home: home}, else: config
  end

  defp configured_native_home(home) when is_binary(home) do
    configured =
      if Tightbeam.Homes.own_profile?(home),
        do: nil,
        else: explicit_path(:antigravity_native_home)

    cond do
      home == "" ->
        {:error, {:unverified_antigravity_native_home, "native home path is not configured"}}

      not absolute?(home) ->
        {:error,
         {:unverified_antigravity_native_home,
          "native home path #{inspect(home)} must be a normalized absolute path"}}

      configured not in [nil, home] ->
        {:error,
         {:unverified_antigravity_native_home,
          "native home path #{home} does not match configured path #{configured}"}}

      true ->
        :ok
    end
  end

  defp configured_native_home(_home),
    do: {:error, {:unverified_antigravity_native_home, "native home path is not configured"}}

  @impl true
  def preflight_launch(target, home, opts) do
    with :ok <- native_ready(target, home), do: {:ok, opts}
  end

  @impl true
  def prepare_launch(target, home, opts) do
    config = account_config(target_configuration(target, opts), home)

    cond do
      not Tightbeam.FeatureFlags.antigravity_interactive?() ->
        launch_refusal(:antigravity_interactive_disabled)

      not configured?() ->
        launch_refusal(:unverified_antigravity_runtime)

      not Support.local?(target) ->
        with :ok <- native_ready(target, home) do
          {:ok, cmd: satellite_command(config), antigravity_cli: config}
        end

      not is_nil(execution_platform()) ->
        case interactive_cli_launch(
               config.binary,
               config.home,
               config.cli_bin,
               launch_env_opts(config)
             ) do
          {:ok, launch} ->
            {:ok, Keyword.put(launch, :antigravity_cli, config)}

          {:error, reason} ->
            launch_refusal(reason)
        end

      true ->
        launch_refusal(:unsupported_antigravity_interactive_runtime)
    end
  end

  defp launch_refusal({reason, detail}) when is_atom(reason) and is_binary(detail),
    do: launch_refusal(reason, detail)

  defp launch_refusal(reason) when is_atom(reason), do: launch_refusal(reason, nil)

  defp launch_refusal(reason, detail) when is_atom(reason) do
    base_message =
      case reason do
        :antigravity_provision_failed ->
          "Could not provision the pinned Antigravity CLI on the execution host. Check platform support and access to the Google download, then retry."

        :unverified_antigravity_target ->
          "Antigravity requires a verified runtime and private profile on the execution host."

        :unverified_antigravity_native_home ->
          "Antigravity requires a dedicated private native profile."

        :antigravity_cli_settings_unverified ->
          "Antigravity profile settings failed verification."

        _ ->
          "Antigravity cannot launch on this placement."
      end

    message =
      if is_binary(detail) and String.trim(detail) != "",
        do: "#{base_message} (#{String.trim(detail)})",
        else: base_message

    {:error, %{code: Atom.to_string(reason), message: message}}
  end

  @impl true
  def materialize_skills(target, cwd, snapshot) do
    snapshot =
      Tightbeam.Identity.materialize_for_harness!(target, snapshot, cwd, ".agents/skills")

    {:ok, _} =
      Target.run(
        target.host_config.ssh,
        "project_intent_hook",
        %{
          cwd: cwd,
          hook: Tightbeam.Harness.Intent.antigravity_hook(cwd)
        },
        Map.get(target, :sh, &Support.system_cmd_out/1)
      )

    snapshot
  end

  @doc "Create the launch settings in a dedicated native home or verify the existing settings."
  def prepare_cli_home(home) when is_binary(home) do
    config = Path.join([home, ".gemini", "antigravity-cli"])
    settings = Path.join(config, "settings.json")

    with {:absolute, true} <- {:absolute, Path.type(home) == :absolute},
         :ok <- private_native_home(home),
         :ok <- write_or_check_cli_settings(settings) do
      :ok
    else
      {:absolute, false} ->
        {:error,
         {:antigravity_cli_settings_unverified,
          "native home path #{inspect(home)} must be absolute"}}

      {:error, detail} when is_binary(detail) ->
        {:error, {:antigravity_cli_settings_unverified, detail}}

      {:error, reason} ->
        {:error,
         {:antigravity_cli_settings_unverified,
          "could not prepare #{settings}: #{inspect(reason)}"}}
    end
  end

  def prepare_cli_home(_home),
    do: {:error, {:antigravity_cli_settings_unverified, "native home path is not configured"}}

  defp inspect_cli_home(home) do
    settings = Path.join([home, ".gemini", "antigravity-cli", "settings.json"])

    with :ok <- private_native_home(home) do
      case File.lstat(settings) do
        {:error, :enoent} -> :ok
        {:ok, _} -> check_cli_settings(settings)
        {:error, reason} -> {:error, "could not stat #{settings}: #{reason}"}
      end
    end
  end

  @doc """
  Remove the PreInvocation identity hook entry earlier Tightbeam versions
  wrote into a workspace's `.agents/hooks.json`. Identity now travels as the
  ACP system prompt, and the old entry would keep injecting a stale copy.
  """
  def discard_identity_hook(destination, cwd) do
    case Target.stream(destination, "discard_identity_hook", %{cwd: cwd}) do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        Logger.warning("Antigravity identity hook removal failed (#{error_class(reason)})")
        {:error, :antigravity_identity_hook_not_removed}
    end
  end

  @doc false
  def discard_moved_identity_hook(target, cwd) do
    stream = Map.get(target, :stream, &Target.stream/3)

    case stream.(target.host_config.ssh, "discard_identity_hook", %{cwd: cwd}) do
      {:ok, _} -> :ok
      _ -> {:error, "Antigravity could not clean the moved workspace."}
    end
  end

  defp private_native_home(home) do
    gemini = Path.join(home, ".gemini")

    with :ok <- private_directory(home),
         :ok <- private_directory(gemini),
         do: private_directory(Path.join(gemini, "antigravity-cli"))
  end

  defp private_directory(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :directory, mode: mode}} ->
        if Bitwise.band(mode, 0o077) == 0 do
          :ok
        else
          {:error,
           "profile directory #{path} has non-private permissions #{format_mode(mode)}; must not allow group/other access"}
        end

      {:ok, %File.Stat{type: type}} ->
        {:error, "profile path #{path} is #{type}, expected directory"}

      {:error, :enoent} ->
        {:error, "profile directory #{path} does not exist"}

      {:error, reason} ->
        {:error, "could not stat profile directory #{path}: #{reason}"}
    end
  end

  defp format_mode(mode) do
    mode
    |> Bitwise.band(0o777)
    |> Integer.to_string(8)
    |> String.pad_leading(3, "0")
    |> then(&("0" <> &1))
  end

  defp write_or_check_cli_settings(path) do
    case File.write(path, JSON.encode!(@cli_settings), [:exclusive]) do
      :ok -> :ok
      {:error, :eexist} -> check_cli_settings(path)
      {:error, reason} -> {:error, "could not write #{path}: #{reason}"}
    end
  end

  defp check_cli_settings(path) do
    with {:lstat, {:ok, %File.Stat{type: :regular}}} <- {:lstat, File.lstat(path)},
         {:read, {:ok, bytes}} <- {:read, File.read(path)},
         {:decode, {:ok, settings}} when is_map(settings) <- {:decode, JSON.decode(bytes)} do
      validate_cli_settings(settings, path)
    else
      {:lstat, {:ok, %File.Stat{type: type}}} ->
        {:error, "#{path} is #{type}, expected regular file"}

      {:lstat, {:error, reason}} ->
        {:error, "could not stat #{path}: #{reason}"}

      {:read, {:error, reason}} ->
        {:error, "could not read #{path}: #{reason}"}

      {:decode, {:ok, _non_object}} ->
        {:error, "#{path} must contain a JSON object"}

      {:decode, {:error, reason}} ->
        {:error, "#{path} contains invalid JSON (#{inspect(reason)})"}
    end
  end

  defp validate_cli_settings(settings, path) do
    cond do
      not Map.has_key?(settings, "toolPermission") ->
        {:error, ~s[#{path} is missing required setting "toolPermission" (expected "strict")]}

      Map.get(settings, "toolPermission") !== "strict" ->
        {:error,
         ~s(#{path} setting "toolPermission" must be "strict", got #{inspect(Map.get(settings, "toolPermission"))})}

      Map.get(settings, "agentMode", "") !== "" ->
        {:error,
         ~s(#{path} setting "agentMode" must be "", got #{inspect(Map.get(settings, "agentMode"))})}

      Map.get(settings, "allowNonWorkspaceAccess", false) !== false ->
        {:error,
         ~s(#{path} setting "allowNonWorkspaceAccess" must be false, got #{inspect(Map.get(settings, "allowNonWorkspaceAccess"))})}

      Map.get(settings, "enableTerminalSandbox", false) !== false ->
        {:error,
         ~s(#{path} setting "enableTerminalSandbox" must be false, got #{inspect(Map.get(settings, "enableTerminalSandbox"))})}

      true ->
        :ok
    end
  end

  defp sha256(path) do
    path
    |> File.stream!(64 * 1024)
    |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end

  def capabilities(%{"protocolVersion" => 1, "agentCapabilities" => capabilities})
      when is_map(capabilities) do
    sessions = Map.get(capabilities, "sessionCapabilities")
    extensions = Map.get(capabilities, "_meta")
    vendor = if is_map(extensions), do: Map.get(extensions, "antigravity")
    prompt = if is_map(vendor), do: Map.get(vendor, "systemPrompt")

    {:ok,
     %{
       load: capabilities["loadSession"] == true,
       close: is_map(sessions) and is_map(sessions["close"]),
       resume: is_map(sessions) and is_map(sessions["resume"]),
       append_system_prompt: is_map(prompt) and prompt["append"] == true
     }}
  end

  def capabilities(_response), do: {:error, :invalid_antigravity_initialize}
end
