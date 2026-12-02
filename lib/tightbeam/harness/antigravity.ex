defmodule Tightbeam.Harness.Antigravity do
  @moduledoc """
  Credential-free discovery and turn classification for Antigravity ACP.

  This module is outside the harness registry. Both live profiles require
  independent authorization and evidence before they can acquire a runtime.
  """

  alias Tightbeam.Harness.Support

  @external_resource Path.expand("../../../priv/antigravity/pre_invocation.py", __DIR__)
  @identity_hook File.read!(@external_resource)

  def identity_hook_source, do: @identity_hook

  def identity_digest(guidance) when is_binary(guidance),
    do: Base.encode16(:crypto.hash(:sha256, guidance), case: :lower)

  def session_config(_session, _guidance) do
    %{
      meta: %{},
      effort_config: "effort",
      resident_model_switch: :in_place,
      canonical_model_prefixes: []
    }
  end

  def classify_auth_event(_event), do: :unknown
  def classify_subagent_event(_event), do: :unknown

  def check_identity_wiring(cwd, %{python: python, wrapper: wrapper, identity: identity}, digest)
      when is_binary(cwd) and is_binary(python) and is_binary(wrapper) and is_binary(identity) and
             is_binary(digest) do
    command = [python, "-I", wrapper, "check", python, cwd, identity, digest]

    with true <- Enum.all?([python, wrapper, cwd, identity], &(Path.type(&1) == :absolute)),
         {:ok, @identity_hook} <- File.read(wrapper),
         {:ok, {_, 0}} <-
           Support.bounded_run(
             fn [binary | args] -> System.cmd(binary, args, stderr_to_stdout: true) end,
             command,
             3_000
           ) do
      :ok
    else
      _ -> {:error, :antigravity_identity_hook_unverified}
    end
  end

  def check_identity_wiring(_cwd, _wiring, _digest), do: {:error, :antigravity_identity_hook_unverified}

  @runtimes %{
    cli: [
      %{
        platform: :linux_x86_64,
        version: "1.5.18",
        sha256: "7c96ad8c944c1a8d195ca34d2041a3d74d5166c96662b52183b748a3c455d52f",
        args: ["acp"]
      },
      %{
        platform: :darwin_arm64,
        version: "1.5.21",
        sha256: "fcfb9a1f8858539d5614be91dd7466becaeeb7df48ef046c6bfa13594478c905",
        args: ["acp"]
      }
    ],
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
    with [_ | _] = candidates <- Map.get(@runtimes, distribution),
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
    File.Error -> {:error, :unverified_antigravity_runtime}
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

  def profile(%{
        trigger_source: "human",
        direct_device_post: true,
        wake_id: nil,
        assignment_id: nil,
        job_ref: nil,
        request_ref: nil,
        origin: "user:" <> user
      })
      when byte_size(user) > 0,
      do: :interactive

  def profile(_turn), do: :background

  def admit_live(turn), do: {:error, {:antigravity_unavailable, profile(turn)}}
end
