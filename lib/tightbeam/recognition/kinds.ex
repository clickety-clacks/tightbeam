defmodule Tightbeam.Recognition.Kinds do
  @moduledoc """
  The follow-up kinds this build can write and replay.

  A row whose kind is missing here was written by another build. It is kept
  for a build that knows it rather than failed.
  """

  @kinds %{
           "row-commit-effects" => Tightbeam.Recognition.RowCommitEffects,
           "condition-fact-recognition" => Tightbeam.Recognition.ConditionFactRecognition
         }
         # Kinds handled above this layer, such as filing remedies, are wired in
         # by the build's configuration.
         |> Map.merge(Application.compile_env!(:tightbeam, :recognition_kinds))
         # Test builds add scripted kinds; release builds compile none.
         |> Map.merge(Application.compile_env(:tightbeam, :test_recognition_kinds, %{}))

  @spec fetch(String.t()) :: {:ok, module()} | :error
  def fetch(kind) when is_binary(kind), do: Map.fetch(@kinds, kind)

  @doc "Refuse a module that is not this build's handler for its own kind."
  @spec writable!(module()) :: module()
  def writable!(module) when is_atom(module) do
    kind =
      if Code.ensure_loaded?(module) and function_exported?(module, :kind, 0),
        do: module.kind()

    case is_binary(kind) and fetch(kind) do
      {:ok, ^module} ->
        # Exactly one way to carry the work out, so replay never has to choose.
        if function_exported?(module, :replay, 3) == outside_transaction?(module),
          do:
            raise(
              ArgumentError,
              "#{inspect(module)} must define exactly one of replay/3 or run/4"
            )

        module

      _ ->
        raise ArgumentError, "#{inspect(module)} is not a registered follow-up kind"
    end
  end

  @doc "Whether a loaded handler carries its work out outside a transaction."
  @spec outside_transaction?(module()) :: boolean()
  def outside_transaction?(module) when is_atom(module), do: function_exported?(module, :run, 4)
end
