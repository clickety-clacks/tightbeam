defmodule Tightbeam.Harness.OpenCode.Launcher do
  @moduledoc """
  Runs `priv/opencode-launcher.cjs` on the host a session or catalog is for.

  OpenCode has no sign-in of its own in Tightbeam. The launcher reads the API
  keys the providers' own harnesses hold on that host and writes OpenCode's
  configuration into its private home, so no key passes through the gateway.
  """

  alias Tightbeam.{Credentials, ErrorDiagnostic, Placement, ProviderEndpoints}
  alias Tightbeam.Harness.Support
  alias Tightbeam.LocalOpenAi.Providers

  @external_resource Path.expand("../../../../priv/opencode-launcher.cjs", __DIR__)
  @source File.read!(@external_resource)

  # OpenCode's name for each provider and where that provider's harness keeps an
  # API key: the whole file, or a field of it. The metadata beside a file says
  # whether it holds an API key or a subscription sign-in.
  @sources [
    {:anthropic, "anthropic", [], true},
    {:openai, "openai", ["OPENAI_API_KEY"], true},
    {:opencode_go, "opencode-go", ["opencode-go", "key"], false}
  ]

  @local_suffix "@local"

  @timeout_ms 60_000

  def source, do: @source

  @doc "The providers with one API key per machine, by OpenCode's name."
  def providers,
    do: Map.new(@sources, fn {provider, id, _field, _metadata?} -> {id, provider} end)

  @doc """
  OpenCode's name for a local provider: its own, unless it is also the name of one
  of `providers/0`. A local provider's name cannot hold the `@` that tells the two
  apart.
  """
  def local_id(name), do: if(is_map_key(providers(), name), do: name <> @local_suffix, else: name)

  @doc "The local provider OpenCode's name `id` stands for; reverses `local_id/1`."
  def local_name(id), do: String.replace_suffix(id, @local_suffix, "")

  @doc "Write OpenCode's configuration and sign-ins into `home`."
  def compose(target, home), do: run(target, home, "compose")

  @doc "List the models OpenCode offers with them, from a home inside `home`."
  def catalog(target, home), do: run(target, home, "catalog")

  @doc "Ask `model` for one word, in a home of the check's own."
  def check(target, home, model, plugin, timeout_ms) do
    # Stop OpenCode there before giving up on the answer here.
    options = %{
      model: model,
      plugin: Base.encode64(plugin),
      timeoutMs: max(timeout_ms - 5_000, 1_000)
    }

    run(target, home, "check", options, timeout_ms)
  end

  defp run(target, home, mode, options \\ %{}, timeout_ms \\ @timeout_ms) do
    spec = Map.merge(spec(target, home), options)

    # The launcher comes in on stdin, so a host needs nothing installed first.
    script =
      "exec 2>&1\nPATH=#{path(target)}; export PATH\n" <>
        "command -v opencode >/dev/null || exit 127\n" <>
        "printf %s #{Base.encode64(@source)} | base64 -d | " <>
        "node - #{mode} #{Support.shell_quote(JSON.encode!(spec))}"

    command = Support.catalog_probe_argv(target.host_config.ssh, script)

    case Support.bounded_run(target.sh, command, timeout_ms) do
      {:ok, {output, 0}} -> decode(output)
      {:ok, {_output, 127}} -> {:error, {:executable_not_found, "opencode"}}
      {:ok, {output, _exit}} when is_binary(output) -> {:error, {:launcher_failed, text(output)}}
      {:ok, {:error, reason}} -> {:error, {:launcher_failed, inspect(reason)}}
      {:error, reason} -> {:error, {:launcher_failed, inspect(reason)}}
    end
  end

  # Its answer is its last line; a warning from Node can come before it.
  defp decode(output) do
    with line when is_binary(line) <- output |> String.split("\n", trim: true) |> List.last(),
         {:ok, %{"providers" => providers} = answer} when is_list(providers) <- JSON.decode(line) do
      {:ok, answer}
    else
      _ -> {:error, {:launcher_failed, text(output)}}
    end
  end

  defp text(output),
    do: output |> String.trim() |> ErrorDiagnostic.redact_text() |> String.slice(0, 1_000)

  @doc "The PATH OpenCode runs with on the target host, as a shell word."
  def path(target) do
    case Placement.adapter_path(target, target.host_config) do
      path when target.host_config.ssh == nil -> Support.shell_quote(path)
      path -> Support.shell_quote(String.trim_trailing(path, ":$PATH")) <> inherited(path)
    end
  end

  defp inherited(path), do: if(String.ends_with?(path, ":$PATH"), do: ~s(:"$PATH"), else: "")

  defp spec(target, home) do
    base_dir = target.host_config.base_dir

    %{
      home: home,
      local: Providers.providers_dir(base_dir),
      localSuffix: @local_suffix,
      sources:
        for {provider, id, field, metadata?} <- @sources do
          %{
            id: id,
            file: key_file(target, provider),
            metadata:
              if(metadata?,
                do: Credentials.metadata_path(base_dir, target.host_name, provider, "shared")
              ),
            field: field,
            baseURL: test_base_url(id)
          }
        end,
      identitySkill: Tightbeam.Harness.OpenCode.identity_skill_name(),
      sessionSkills: Tightbeam.Harness.OpenCode.skills_path()
    }
  end

  defp key_file(target, provider) do
    home = Credentials.borrowed_home(Map.get(target, :accounts, %{}), target, provider)
    home && Credentials.credential_path(home, provider)
  end

  defp test_base_url(id) do
    case ProviderEndpoints.configured() do
      %{^id => base} -> base <> "/v1"
      _ -> nil
    end
  end
end
