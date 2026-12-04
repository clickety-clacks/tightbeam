defmodule Tightbeam.DBObservationTestClock do
  @moduledoc false
  @source Path.expand("../../lib/tightbeam/db_observation.ex", __DIR__)
  @external_resource @source
  @key {__MODULE__, :now}

  def reset, do: Process.put(@key, 0)
  def monotonic_time, do: Process.get(@key, 0)

  def monotonic_time(unit),
    do: System.convert_time_unit(monotonic_time(), :native, unit)

  def advance(milliseconds) do
    Process.put(
      @key,
      monotonic_time() + System.convert_time_unit(milliseconds, :millisecond, :native)
    )
  end

  # Compile the actual implementation with only its module name and clock changed.
  # A process-local clock leaves concurrent tests and the real DB owner untouched.
  source = @source |> File.read!() |> Code.string_to_quoted!()

  clocked =
    Macro.prewalk(source, fn
      {:defmodule, meta, [{:__aliases__, alias_meta, [:Tightbeam, :DBObservation]}, body]} ->
        {:defmodule, meta,
         [{:__aliases__, alias_meta, [:Tightbeam, :ClockedDBObservation]}, body]}

      {{:., meta, [{:__aliases__, alias_meta, [:System]}, :monotonic_time]}, call_meta, args} ->
        {{:., meta,
          [{:__aliases__, alias_meta, [:Tightbeam, :DBObservationTestClock]}, :monotonic_time]},
         call_meta, args}

      node ->
        node
    end)

  Code.compile_quoted(clocked, @source)
end
