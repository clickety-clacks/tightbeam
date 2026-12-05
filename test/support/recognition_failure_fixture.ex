defmodule Tightbeam.RecognitionFailureFixture do
  @moduledoc false
  @source Path.expand("../../lib/tightbeam/recognition.ex", __DIR__)
  @external_resource @source

  # Expose a single production retry attempt under a test-only module name.
  # The worker's scheduling and pass budget do not decide diagnostic assertions;
  # checksum validation, callback dispatch and failure persistence stay unchanged.
  source =
    @source
    |> File.read!()
    |> Code.string_to_quoted!()
    |> Macro.prewalk(fn
      {:defmodule, meta, [{:__aliases__, alias_meta, [:Tightbeam, :Recognition]}, body]} ->
        {:defmodule, meta,
         [{:__aliases__, alias_meta, [:Tightbeam, :RecognitionFailureAttempt]}, body]}

      {:defp, meta, [{:retry_one, _, args} = head, body]} when length(args) == 5 ->
        {:def, meta, [head, body]}

      node ->
        node
    end)

  Code.compile_quoted(source, @source)
end
