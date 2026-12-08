defmodule Tightbeam.ProviderEndpoints do
  @moduledoc """
  Test-only provider base URLs (`TIGHTBEAM_TEST_PROVIDER_BASE_URLS`).

  End-to-end runs point Tightbeam at a local fake model server. Unset, which is
  the shipped default and what production uses, every provider call goes to the
  vendor URL written in the code.

  The value is a comma-separated list of `provider=base-url` pairs:

      anthropic=http://127.0.0.1:18080,openai=http://127.0.0.1:18080

  * `anthropic` replaces `https://api.anthropic.com` in Tightbeam's own Claude
    calls (model list, API-key liveness, OAuth profile) and is given to Claude
    harness processes as `ANTHROPIC_BASE_URL`.
  * `openai` replaces `https://api.openai.com` and `https://chatgpt.com` in
    Tightbeam's own Codex calls (model lists and liveness) and is given to
    harness processes as `OPENAI_BASE_URL` with `/v1` appended.
  * `gemini` is given to Antigravity as `GOOGLE_GEMINI_BASE_URL`, with the
    placeholder `GEMINI_API_KEY` below, and Tightbeam signs Antigravity in with
    its API-key method instead of the Google sign-in.

  The `tightbeam` CLI reads the same variable for its onboarding key validation.
  """

  @vendor_origins %{
    "anthropic" => ["https://api.anthropic.com"],
    "openai" => ["https://api.openai.com", "https://chatgpt.com"],
    "gemini" => ["https://generativelanguage.googleapis.com"]
  }

  # The fake model server does not check keys; Antigravity requires one to be set.
  @gemini_placeholder_key "tightbeam-test-provider"

  @doc "Parse the setting's value. Refuses anything it does not understand."
  @spec parse!(String.t(), String.t()) :: %{String.t() => String.t()}
  def parse!(value, env) do
    value
    |> String.split(",", trim: true)
    |> Enum.reduce(%{}, fn pair, acc ->
      with [provider, base] <- String.split(String.trim(pair), "=", parts: 2),
           true <- Map.has_key?(@vendor_origins, provider),
           false <- Map.has_key?(acc, provider),
           %URI{scheme: scheme, host: host}
           when scheme in ["http", "https"] and host not in [nil, ""] <-
             URI.parse(base) do
        Map.put(acc, provider, String.trim_trailing(base, "/"))
      else
        _ ->
          raise ArgumentError,
                "#{env} must be comma-separated provider=http(s)-base-url pairs " <>
                  "with providers from #{Enum.join(Map.keys(@vendor_origins), ", ")}, " <>
                  "each at most once; got #{inspect(pair)}"
      end
    end)
  end

  @doc "The configured base URLs, or an empty map when the setting is unset."
  @spec configured() :: %{String.t() => String.t()}
  def configured, do: Tightbeam.FeatureFlags.read(:test_provider_base_urls) || %{}

  @doc """
  The URL Tightbeam should call for a vendor URL written in the code. Returns
  the URL unchanged unless the setting names a base for that vendor.
  """
  @spec url(String.t()) :: String.t()
  def url(vendor_url) do
    Enum.find_value(configured(), vendor_url, fn {provider, base} ->
      Enum.find_value(Map.fetch!(@vendor_origins, provider), fn origin ->
        if vendor_url == origin or String.starts_with?(vendor_url, origin <> "/"),
          do: base <> String.replace_prefix(vendor_url, origin, "")
      end)
    end)
  end

  @doc "Antigravity's launch variables for a configured `gemini` base, else none."
  @spec gemini_env() :: [{String.t(), String.t()}]
  def gemini_env do
    case configured() do
      %{"gemini" => base} ->
        [{"GOOGLE_GEMINI_BASE_URL", base <> "/"}, {"GEMINI_API_KEY", @gemini_placeholder_key}]

      _ ->
        []
    end
  end

  @doc "Whether Antigravity signs in with its API-key method."
  @spec gemini?() :: boolean()
  def gemini?, do: Map.has_key?(configured(), "gemini")

  @doc "Environment variables that point harness CLIs at the configured bases."
  @spec harness_env() :: [{String.t(), String.t()}]
  def harness_env do
    configured = configured()

    Enum.flat_map(
      [{"anthropic", "ANTHROPIC_BASE_URL", ""}, {"openai", "OPENAI_BASE_URL", "/v1"}],
      fn {provider, name, suffix} ->
        case configured do
          %{^provider => base} -> [{name, base <> suffix}]
          _ -> []
        end
      end
    )
  end
end
