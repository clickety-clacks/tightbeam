defmodule Tightbeam.Schema.Restoration do
  @moduledoc false

  require Logger

  defmacro with_diagnostics(operation, do: migration, after: restoration) do
    quote do
      unquote(__MODULE__).run(
        unquote(operation),
        fn -> unquote(migration) end,
        fn -> unquote(restoration) end
      )
    end
  end

  @doc false
  def run(operation, migration, restoration) do
    try do
      migration.()
    catch
      kind, reason ->
        stacktrace = __STACKTRACE__
        restore(operation, restoration, failure_class(kind, reason))
        :erlang.raise(kind, reason, stacktrace)
    else
      result ->
        prior =
          case result do
            {:error, reason} -> failure_class(:error, reason)
            _ -> nil
          end

        restore(operation, restoration, prior)
        result
    end
  end

  defp restore(operation, restoration, prior_failure) do
    restoration.()
  catch
    kind, reason ->
      stacktrace = __STACKTRACE__
      prior = if prior_failure, do: " (replaced #{prior_failure})", else: ""

      Logger.warning(
        "#{operation} PRAGMA restoration failed: #{failure_class(kind, reason)}#{prior}"
      )

      :erlang.raise(kind, reason, stacktrace)
  end

  @doc false
  def failure_class(:error, %{__exception__: true, __struct__: class}), do: inspect(class)
  def failure_class(:error, {:badmatch, _value}), do: "MatchError"
  def failure_class(:error, _reason), do: "error"
  def failure_class(kind, _reason), do: Atom.to_string(kind)
end
