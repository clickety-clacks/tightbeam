defmodule Tightbeam.StartupPhase do
  @moduledoc false

  require Logger
  alias Tightbeam.ErrorDiagnostic

  def run(phase, fun) do
    case fun.() do
      {:error, reason} = failure ->
        failed(phase, summary(reason))
        failure

      value ->
        Logger.info("startup #{phase}: succeeded")
        value
    end
  rescue
    error ->
      failed(phase, summary(error))
      reraise error, __STACKTRACE__
  catch
    kind, reason ->
      failed(phase, ErrorDiagnostic.safe_log_summary({kind, reason}))
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  def skip(phase, reason), do: Logger.info("startup #{phase}: skipped (#{reason})")

  defp failed(phase, detail), do: Logger.error("startup #{phase}: failed (#{detail})")

  defp summary({:shutdown, {:failed_to_start_child, _child, reason}}),
    do: summary(reason)

  defp summary({:EXIT, reason}), do: summary(reason)

  defp summary({%{__exception__: true} = error, stack}) when is_list(stack),
    do: summary(error)

  defp summary(%MatchError{term: {:error, cause}}), do: "MatchError: #{summary(cause)}"
  defp summary(%CaseClauseError{term: {:error, cause}}), do: "CaseClauseError: #{summary(cause)}"

  defp summary(%{__exception__: true, __struct__: type, message: message})
       when is_binary(message),
       do: "#{inspect(type)}: #{ErrorDiagnostic.redact_text(message)}"

  defp summary(%type{} = error) when type in [File.Error, File.RenameError],
    do: "#{inspect(type)}: #{ErrorDiagnostic.redact_text(Exception.message(error))}"

  defp summary(%{__exception__: true} = error), do: ErrorDiagnostic.safe_log_summary(error)

  defp summary({:no_harness_cli, message}),
    do: "no_harness_cli: #{ErrorDiagnostic.redact_text(message)}"

  defp summary(message) when is_binary(message), do: ErrorDiagnostic.redact_text(message)
  defp summary(reason) when is_atom(reason), do: "error: #{reason}"
  defp summary(reason), do: ErrorDiagnostic.safe_log_summary({:error, reason})
end
