defmodule Tightbeam.HarnessVersionSeen do
  @moduledoc """
  Publishes the first successful observation of a Claude Code or Codex CLI
  engine version. The first host is included in the condition-fact scope.

  See `docs/harness-version-seen.md` for the consumer contract.
  """

  alias Tightbeam.ConditionFacts

  @kind "harness-version-seen"
  @origin "process:tightbeam"
  @harnesses ~w(claude codex)

  @doc false
  def record(db, scheduler, observation) do
    case input(observation) do
      {:ok, fact_input} ->
        ConditionFacts.file_idempotent_with_effect(db, scheduler, fact_input)

      :skip ->
        {:skip, false}
    end
  end

  @doc false
  def input(%{harness: harness, version: version, host: host})
      when harness in @harnesses and is_binary(version) and is_binary(host) do
    if valid_text?(version) and valid_text?(host) do
      scope =
        JSON.encode!(%{
          "engineVersion" => version,
          "firstHost" => host,
          "harness" => harness
        })

      {:ok,
       %{
         kind: @kind,
         scope: scope,
         origin: @origin,
         idempotency_key: "harness-version-seen:v1:#{harness}:#{version}"
       }}
    else
      :skip
    end
  end

  def input(_), do: :skip

  defp valid_text?(value),
    do: String.valid?(value) and value == String.trim(value) and value != ""
end
