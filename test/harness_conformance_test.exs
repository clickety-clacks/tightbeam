defmodule Tightbeam.HarnessConformanceTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.Harness

  @manifest_path Path.expand("../lib/tightbeam/harness/bundle.json", __DIR__)
  @external_resource @manifest_path
  @manifest @manifest_path |> File.read!() |> JSON.decode!()
  @contract @manifest["vector_contract"]
  @harnesses Enum.uniq(Harness.known() ++ [Harness.Fixture])

  test "every registered adapter implements the required recovery operation" do
    assert {:recovery_check, 4} in Harness.behaviour_info(:callbacks)
    refute {:recovery_check, 4} in Harness.behaviour_info(:optional_callbacks)

    for harness <- @harnesses do
      Code.ensure_loaded!(harness)
      assert function_exported?(harness, :recovery_check, 4), inspect(harness)
      assert Harness.RecoveryProbe.supported_harness?(harness.wire_name())
    end
  end

  for harness <- @harnesses do
    test "#{inspect(harness)} satisfies every manifest conformance vector" do
      prior = Application.fetch_env(:tightbeam, :antigravity_interactive)
      Application.put_env(:tightbeam, :antigravity_interactive, false)

      on_exit(fn ->
        case prior do
          {:ok, value} -> Application.put_env(:tightbeam, :antigravity_interactive, value)
          :error -> Application.delete_env(:tightbeam, :antigravity_interactive)
        end
      end)

      vectors = unquote(harness).conformance_vectors()

      assert MapSet.new(Map.keys(vectors)) == MapSet.new(Map.keys(@contract))

      Enum.each(@contract, fn {callback, contract} ->
        callback_vectors = Map.fetch!(vectors, callback)

        assert MapSet.new(callback_vectors, & &1.case) ==
                 MapSet.new(contract["required_cases"])

        Enum.each(callback_vectors, fn vector ->
          assert Harness.Support.observe_vector(unquote(harness), callback, vector) ==
                   vector.expected,
                 "#{inspect(unquote(harness))} #{callback}/#{vector.case} violated " <>
                   contract["oracle"]

          case vector.support do
            :supported ->
              :ok

            {:unsupported, divergence} ->
              assert String.starts_with?(divergence, "DIV-")
          end
        end)
      end)
    end
  end
end
