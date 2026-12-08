defmodule Tightbeam.HarklightFailures do
  @moduledoc false

  require Logger

  alias Tightbeam.{DB, DBObservation, ErrorDiagnostic}

  @request_id ~S/(?:None|Some\(("(?:[^"\\]|\\.)*")\))/
  @debug_option ~S/(?:None|Some\("(?:[^"\\]|\\.)*"\))/
  @listen_http ~r/\Aserver returned HTTP (\d{3}): (#{@debug_option}) \(request ID #{@debug_option}\)\z/
  @listen_batch ~r/\Alisten: live updates paused: server returned HTTP 500: Some\("internal_error"\) \(request ID #{@request_id}\)\z/
  @listen_close ~r/\Alisten: live updates paused: internal_error \(Request-Id #{@request_id}\)\z/
  @invalid_listen_records ["invalid agent change or cursor", "invalid agent snapshot"]
  @unexpected_response "server sent an unexpected response"
  @read_failure ~r/\A([a-z-]+): server returned HTTP 500: Some\("internal_error"\) \(request ID #{@request_id}\)\z/
  # A refusal of a certificate or of this Agent's identity, not a connection
  # that merely dropped during TLS setup.
  @certificate_refusal ~r/invalid peer certificate|certificate expired|certificate not valid yet|fatal alert: (?:BadCertificate|UnsupportedCertificate|CertificateRevoked|CertificateExpired|CertificateUnknown|CertificateRequired|UnknownCA|AccessDenied)|enrolled CA/
  @identity_refusal "this identity is not accepted"
  @unknown_agent_argument ~r/unexpected argument|unrecognized subcommand|unknown command/i

  def ensure_schema(db) do
    DB.execute(db, """
    CREATE TABLE IF NOT EXISTS harklight_operation_pauses (
      opId TEXT PRIMARY KEY,
      diagnostic TEXT NOT NULL
    );
    CREATE TABLE IF NOT EXISTS harklight_operation_guards (
      opId TEXT PRIMARY KEY
    );
    """)
  end

  def log_db_failure(step, error), do: log_local_failure(step, db_diagnostic_class(error))

  defp db_diagnostic_class(%DB.Error{message: message}),
    do: sqlite_diagnostic_class({:error, message})

  defp db_diagnostic_class(%MatchError{term: {:error, cause}}) when is_exception(cause),
    do: db_diagnostic_class(cause)

  defp db_diagnostic_class(%MatchError{term: term} = error),
    do: sqlite_diagnostic_class(term) || local_class(error)

  defp db_diagnostic_class(error), do: local_class(error)

  defp sqlite_diagnostic_class({:error, "no such table: " <> _}), do: "sqlite_missing_table"
  defp sqlite_diagnostic_class({:error, "no such column: " <> _}), do: "sqlite_missing_column"
  defp sqlite_diagnostic_class({:error, "malformed JSON"}), do: "sqlite_malformed_json"
  defp sqlite_diagnostic_class(result), do: DBObservation.sqlite_class(result)

  def log_local_failure(step, class) do
    Logger.warning("Harklight #{step} failed (#{class}).")
  end

  def local_class(%ErlangError{original: reason}) do
    if cause = runner_cause(reason), do: "ErlangError, #{cause}", else: "ErlangError"
  end

  def local_class({:invalid_byte, _offset, _byte}), do: "json_invalid_byte"
  def local_class({:unexpected_end, _offset}), do: "json_unexpected_end"
  def local_class({:unexpected_sequence, _offset, _bytes}), do: "json_unexpected_sequence"

  def local_class(reason) do
    runner_cause(reason) || term_class(reason)
  end

  defp runner_cause({reason, _context}) when is_atom(reason), do: runner_cause(reason)

  defp runner_cause(reason)
       when reason in [:enoent, :eacces, :eperm, :enotdir, :timeout, :noproc],
       do: Atom.to_string(reason)

  defp runner_cause(_reason), do: nil

  defp term_class(%module{}), do: inspect(module)
  defp term_class(reason) when is_atom(reason), do: "atom error"
  defp term_class(reason) when is_tuple(reason), do: "tuple error"
  defp term_class(_reason), do: "unclassified error"

  def operation_pause(db, op_id) do
    DB.refusable(fn ->
      case DB.query(db, "SELECT diagnostic FROM harklight_operation_pauses WHERE opId=?1", [
             op_id
           ]) do
        {:ok, [[diagnostic]]} -> {:ok, diagnostic}
        {:ok, []} -> {:ok, nil}
        {:error, _reason} = error -> error
      end
    end)
  end

  # Establish custody before an Agent invocation that can write. A crash or
  # a failed pause write leaves this guard in place and requires explicit
  # settlement. Ordinary retryable results release a newly acquired guard.
  def guarded_attempt(db, op_id, mode, invoke) do
    case DB.query(
           db,
           """
           INSERT INTO harklight_operation_guards(opId) VALUES(?1)
           ON CONFLICT(opId) DO NOTHING RETURNING opId
           """,
           [op_id]
         ) do
      {:ok, [[^op_id]]} ->
        result = invoke.()

        unless match?({:internal_error, _, _}, result) do
          case DB.query(db, "DELETE FROM harklight_operation_guards WHERE opId=?1", [op_id]) do
            {:ok, _} ->
              :ok

            {:error, reason} ->
              log_db_failure("operation guard removal", reason)
              Logger.error(guard_diagnostic(op_id))
          end
        end

        {:ok, result}

      {:ok, []} when mode == :explicit ->
        {:ok, invoke.()}

      {:ok, []} ->
        {:error, "harklight_recovery_held"}

      {:error, reason} ->
        log_db_failure("operation guard acquisition", reason)
        {:error, "harklight_recovery_guard_unavailable"}
    end
  end

  def guard_diagnostic(op_id) do
    "Harklight operation #{safe_field(op_id)} has no recorded attempt disposition. Settle the saved operation explicitly."
  end

  def hold_operation(db, operation, op_id, request_id) do
    diagnostic = log_error(operation, request_id, op_id)

    case persist_pause(db, op_id, diagnostic) do
      :ok ->
        {:paused, diagnostic}

      {:error, error} ->
        log_db_failure("recovery pause persistence", error)

        reason =
          "#{diagnostic} Tightbeam could not record the recovery pause. The attempt guard requires explicit settlement."

        Logger.error(reason)
        {:pause_unrecorded, reason}
    end
  end

  defp persist_pause(db, op_id, diagnostic) do
    case DB.owed_work(fn ->
           DB.query(
             db,
             """
             INSERT INTO harklight_operation_pauses(opId,diagnostic) VALUES(?1,?2)
             ON CONFLICT(opId) DO UPDATE SET diagnostic=excluded.diagnostic
             """,
             [op_id, diagnostic]
           )
         end) do
      {:ok, _} ->
        :ok

      {:error, reason} when is_struct(reason, DB.Overloaded) or is_struct(reason, DB.Timeout) ->
        Process.sleep(100)
        persist_pause(db, op_id, diagnostic)

      {:error, _reason} = error ->
        error
    end
  end

  def log_error(operation, request_id, op_id \\ nil) do
    diagnostic = details(operation, request_id, op_id)
    Logger.error(diagnostic)
    diagnostic
  end

  def write_error(
        [
          %{
            "kind" => "outcome_unknown",
            "operation" => operation,
            "op_id" => op_id,
            "status" => 500,
            "error" => "internal_error",
            "retryable" => false
          } = frame
        ],
        7,
        op_id,
        operations
      ) do
    if operation in operations, do: {:internal_error, operation, frame["request_id"]}
  end

  def write_error(_frames, _status, _op_id, _operations), do: nil

  # The Agent can report listen failures in stderr instead of a structured
  # frame. Keep the wording at this boundary.
  def classify_agent_output({:listen_line, line}) do
    line = line |> String.replace_invalid() |> String.trim()

    cond do
      pause = Regex.run(@listen_batch, line) || Regex.run(@listen_close, line) ->
        [_ | captures] = pause
        {:internal_error, "listen", decode_request_id(captures)}

      Regex.match?(~r/\Alisten: (?:.+; reconnecting|live updates resumed)\z/, line) ->
        :progress

      true ->
        case Regex.run(@listen_http, line) || line do
          [_, _, ~s|Some("unsupported")|] ->
            :unsupported_version

          [_, <<"4", _::binary>>, _] ->
            :feed_refused

          "agent feed closed: revoked" ->
            :identity_revoked

          "agent feed closed: " <> reason when reason != "" ->
            :feed_refused

          line when line in @invalid_listen_records ->
            :invalid_response

          _ ->
            if Regex.match?(
                 ~r/\A#{@unexpected_response} \(request ID #{@debug_option}\)\z/,
                 line
               ),
               do: :invalid_response
        end
    end
  end

  def classify_agent_output({:listen_exit, 2, _}), do: {"listener_stopped", "feed_refused"}
  def classify_agent_output({:listen_exit, 5, _}), do: {"listener_stopped", "unsupported_version"}

  def classify_agent_output({:listen_exit, 1, diagnostics}) do
    diagnostic = Enum.join(diagnostics, "\n")

    cond do
      String.contains?(diagnostic, [@unexpected_response | @invalid_listen_records]) ->
        {"listener_stopped", "invalid_response"}

      Regex.match?(
        ~r/server request via configured address .* failed:|could not read HTTP [0-9]+ response/,
        diagnostic
      ) ->
        {"listener_stopped", "transport_error"}

      true ->
        "listener_stopped"
    end
  end

  def classify_agent_output({:listen_exit, _status, _diagnostics}), do: "listener_stopped"

  def classify_agent_output({:refused_identity, diagnostics}) do
    diagnostics
    |> List.wrap()
    |> Enum.any?(&(&1 =~ ~r/server returned HTTP (401: .*unauthorized|403: .*forbidden)/))
  end

  # A stopped listener whose diagnostic shows Tightbeam, the Agent and the
  # Server disagree, rather than a transient outage. Returns what disagrees.
  def incompatibility(diagnostic) when is_binary(diagnostic) do
    cond do
      diagnostic =~ "reason_code=unsupported_version" ->
        "the Server does not support this Agent version (unsupported_version)"

      diagnostic =~ "reason_code=no_pending_route" ->
        "the Agent or the Server lacks the pending read this Tightbeam uses (no_pending_route)"

      diagnostic =~ "invalid_request" ->
        "the Server refused a request as invalid_request"

      Regex.match?(@certificate_refusal, diagnostic) ->
        "the connection was refused over a TLS certificate"

      diagnostic =~ @identity_refusal ->
        "the Server did not accept this Agent's identity certificate"

      Regex.match?(@unknown_agent_argument, diagnostic) ->
        "the Agent did not recognize a command or flag"

      true ->
        nil
    end
  end

  def incompatibility(_diagnostic), do: nil

  # A following Agent retries a refused connection itself and only says so:
  # `listen: <detail>; reconnecting` until `listen: live updates resumed`.
  def reconnect_incompatibility(line) do
    case Regex.run(~r/\Alisten: (.+); reconnecting\z/, String.trim(line)) do
      [_, detail] -> incompatibility(detail)
      nil -> if String.trim(line) == "listen: live updates resumed", do: :resumed
    end
  end

  def classify_agent_output({:pending_options_refused, status, output}) do
    status == 2 and Regex.match?(~r/unexpected argument '--(?:pending|prepare|resume)'/, output)
  end

  def classify_agent_output({:read, output, 1, operation}) do
    case Regex.run(@read_failure, String.trim(output)) do
      [_, ^operation | captures] -> {:internal_error, operation, decode_request_id(captures)}
      _ -> nil
    end
  end

  def classify_agent_output({:read, _output, _status, _operation}), do: nil

  def read_error(output, status, operation),
    do: classify_agent_output({:read, output, status, operation})

  defp decode_request_id([value]) do
    case JSON.decode(value) do
      {:ok, id} -> id
      _ -> nil
    end
  end

  defp decode_request_id(_), do: nil

  def details(operation, request_id, op_id \\ nil) do
    fields = [
      "Harklight internal_error",
      "Operation #{safe_field(operation)}",
      "Request-Id #{safe_field(request_id)}"
    ]

    fields = if op_id, do: fields ++ ["Operation ID #{safe_field(op_id)}"], else: fields
    Enum.join(fields, ". ") <> "."
  end

  defp safe_field(value) when is_binary(value) do
    value
    |> String.replace_invalid()
    |> ErrorDiagnostic.redact_text()
    |> String.replace(~r/[[:cntrl:]]/u, " ")
    |> String.slice(0, 128)
  end

  defp safe_field(_), do: "unavailable"
end
