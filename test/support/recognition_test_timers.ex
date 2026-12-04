defmodule Tightbeam.RecognitionTestTimers do
  @moduledoc false
  @source Path.expand("../../lib/tightbeam/recognition.ex", __DIR__)
  @external_resource @source
  @key {__MODULE__, :timers}

  def monotonic_time(:millisecond), do: 0
  def system_time(:millisecond), do: 10_000

  def reset, do: Process.put(@key, [])

  def send_after(destination, message, interval) do
    true = destination == self()
    timer = make_ref()
    Process.put(@key, Process.get(@key, []) ++ [{timer, interval, message}])
    timer
  end

  def cancel_timer(timer) do
    Process.put(@key, Enum.reject(Process.get(@key, []), &(elem(&1, 0) == timer)))
    false
  end

  def pending, do: Enum.map(Process.get(@key, []), fn {_, ms, message} -> {ms, message} end)

  def fire_next do
    [{_, _, message} | remaining] = Process.get(@key, [])
    Process.put(@key, remaining)
    message
  end

  # Compile the production worker with only its name, clock and timer transport changed.
  # No timer fires until the test delivers it; SQL and callback logic are unchanged.
  clocked =
    @source
    |> File.read!()
    |> Code.string_to_quoted!()
    |> Macro.prewalk(fn
      {:defmodule, meta, [{:__aliases__, alias_meta, [:Tightbeam, :Recognition]}, body]} ->
        {:defmodule, meta, [{:__aliases__, alias_meta, [:Tightbeam, :ClockedRecognition]}, body]}

      {{:., meta, [{:__aliases__, alias_meta, [:Process]}, function]}, call_meta, args}
      when function in [:send_after, :cancel_timer] ->
        {{:., meta, [{:__aliases__, alias_meta, [:Tightbeam, :RecognitionTestTimers]}, function]},
         call_meta, args}

      {{:., meta, [{:__aliases__, alias_meta, [:System]}, function]}, call_meta, args}
      when function in [:monotonic_time, :system_time] ->
        {{:., meta, [{:__aliases__, alias_meta, [:Tightbeam, :RecognitionTestTimers]}, function]},
         call_meta, args}

      node ->
        node
    end)

  Code.compile_quoted(clocked, @source)
end
