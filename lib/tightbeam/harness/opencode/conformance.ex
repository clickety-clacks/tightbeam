defmodule Tightbeam.Harness.OpenCode.Conformance do
  @moduledoc false

  alias Tightbeam.Harness.OpenCode
  alias Tightbeam.Harness.Support

  # Recorded from `opencode acp` 1.19.6 through priv/opencode-launcher.cjs.
  @conversation_missing %{
    "code" => -32_602,
    "message" => "Invalid params: session not found: ses_doesnotexist",
    "data" => %{"sessionId" => "ses_doesnotexist"}
  }
  @account_out %{
    "code" => -32_603,
    "message" =>
      "OpenCode stopped at a provider limit: Weekly usage limit reached. It will reset in 3 days. To continue using this model now, enable usage from your available balance - https://opencode.ai/workspace//go",
    "data" => %{
      "errorKind" => "opencode_provider_limit",
      "plan" => true,
      "provider" => "opencode-go",
      "resetAt" => 1_798_496_542_925,
      "finalError" => "Weekly usage limit reached. It will reset in 3 days."
    }
  }

  @model %{
    "provider" => "opencode-go",
    "id" => "vector",
    "name" => "Vector",
    "status" => "active",
    "limit" => %{"context" => 2_000, "output" => 500},
    "variants" => ["low", "medium"],
    "input" => ["text"],
    "tools" => true
  }

  def vectors do
    {:unsupported, no_capacity} = OpenCode.capacity_usage(%{}, %{})

    Support.conformance_vectors(OpenCode, %{
      wire_name: OpenCode.wire_name(),
      provider: OpenCode.credential_provider(),
      home_scope: OpenCode.wire_name(),
      home_env: nil,
      credential_file: OpenCode.credential_file(),
      capacity: Support.unsupported_capacity_vector(no_capacity),
      credential_live: :unsupported,
      credential_live_unknown_reason: :provider_harness_owns_sign_in,
      credential_live_divergence: "DIV-OPENCODE-BORROWED-SIGN-IN",
      rails_file: OpenCode.plugin_name(),
      rails: %{"hooks" => %{"PreToolUse" => []}},
      skills_path: OpenCode.skills_path(),
      local_extra_env: %{subscription: [], api_key: []},
      rails_env: nil,
      local_home_env: fn _base, _home -> [] end,
      remote_prefix: fn _base, _home, _kind -> [] end,
      remote_rails_env: nil,
      railed_probe: false,
      launch_argv: fn _base, home ->
        [Path.join(home, OpenCode.launcher_name()), "acp", JSON.encode!(%{home: home})]
      end,
      launch_answer: JSON.encode!(%{"providers" => ["opencode-go"], "errors" => %{}}),
      adapter_bin: OpenCode.cli_binary(),
      # The program is the user's own, found on PATH and never installed.
      path_adapter: %{
        present: {:ok, "opencode present"},
        absent:
          {:error,
           %{
             code: "host_unready",
             message:
               "host vector is not ready for opencode: `opencode` and `node` must both be on " <>
                 "its PATH. Install OpenCode there with `npm install -g opencode-ai`, then retry."
           }}
      },
      session_meta: %{},
      cli_name: OpenCode.cli_binary(),
      cli_version: OpenCode.adapter_version(),
      probe_path: :discovered,
      conversation_missing: @conversation_missing,
      account_out: @account_out,
      account: %{
        expected: {:refused, "account_sign_in_unsupported"},
        support: {:unsupported, "DIV-OPENCODE-BORROWED-SIGN-IN"}
      },
      auth_events: [
        %{
          case: "positive",
          envelope: %{"opencode" => %{"auth" => "terminal"}},
          expected: :unknown,
          divergence: "DIV-OPENCODE-NO-AUTH-EVENT"
        },
        %{case: "negative", envelope: %{"unrelated" => true}, expected: :unknown}
      ],
      subagent_events: [
        %{
          case: "positive_start",
          envelope: %{"opencode" => %{"subagent" => "start"}},
          expected: :skip,
          divergence: "DIV-OPENCODE-NO-SUBAGENT-EVENT"
        },
        %{
          case: "positive_stop",
          envelope: %{"opencode" => %{"subagent" => "stop"}},
          expected: :skip,
          divergence: "DIV-OPENCODE-NO-SUBAGENT-EVENT"
        },
        %{case: "negative", envelope: %{"unrelated" => true}, expected: :skip}
      ],
      catalog_expected: %{
        "valid" => {:ok, [entry()]},
        "valid_api_key" => {:ok, [entry()]},
        "malformed" => {:error, {:launcher_failed, "[]"}},
        "unavailable" => {:error, {:launcher_failed, "OpenCode catalog failed: unavailable"}}
      },
      catalog_state: fn case_name, base ->
        %{
          base_dir: base,
          host_name: "vector",
          host_config: %{ssh: nil, base_dir: base},
          options: %{sh: fn _command -> catalog_answer(case_name) end}
        }
      end,
      wire_projection: %{
        "id" => "opencode",
        "wire_name" => "opencode",
        "install_package" => "opencode-ai",
        "cli_binary" => "opencode",
        "process_markers" => ["tightbeam-launch-opencode.cjs"]
      }
    })
  end

  defp catalog_answer("malformed"), do: {"[]\n", 0}
  defp catalog_answer("unavailable"), do: {"OpenCode catalog failed: unavailable\n", 1}

  defp catalog_answer(_valid) do
    answer = %{"providers" => ["opencode-go"], "errors" => %{}, "models" => [@model]}
    {JSON.encode!(answer) <> "\n", 0}
  end

  defp entry do
    %{
      family: "opencode-go/vector",
      context: nil,
      display_name: "Vector",
      name: "Vector",
      efforts: ["low", "medium"],
      max_input_tokens: 2_000,
      capabilities: %{
        "input" => ["text"],
        "max_output_tokens" => 500,
        "supported_reasoning_levels" => [%{"effort" => "low"}, %{"effort" => "medium"}],
        "tool_use" => true
      },
      provider: :opencode_go
    }
  end
end
