defmodule Tightbeam.HarklightCompatibility do
  @moduledoc false
  # Tells the organization's Main when the installed Harklight Agent is not one
  # this Tightbeam release was tested with, and when a listener failure means
  # Tightbeam, the Agent and the Server disagree rather than an outage. Both are
  # reports only: nothing here holds back or slows Harklight.

  require Logger

  alias Tightbeam.{DB, HarklightAgent, HarklightFailures, Org, Wakes}
  alias Tightbeam.DB.Txn

  # The release writes the Agent versions its compatibility run passed. A
  # package without it (a development build or an older release) has tested none.
  def tested_agent_versions do
    path =
      Application.get_env(:tightbeam, :harklight_compatibility_path) ||
        Application.app_dir(:tightbeam, "priv/compatibility.json")

    with {:ok, body} <- File.read(path),
         {:ok, %{"harklightAgent" => %{"supportedVersions" => versions}}} <- JSON.decode(body),
         true <- is_list(versions) do
      Enum.filter(versions, &is_binary/1)
    else
      _ -> []
    end
  end

  # The listener asks the installed Agent for its version once per binary; the
  # incompatibility report reads the answer from here.
  def remember_agent_version(executable, identity, version),
    do: :persistent_term.put({__MODULE__, :agent_version, executable}, {identity, version})

  def agent_version do
    with executable when is_binary(executable) <- HarklightAgent.find_executable() do
      identity =
        with {:ok, stat} <- File.stat(executable), do: {stat.inode, stat.mtime, stat.size}

      case :persistent_term.get({__MODULE__, :agent_version, executable}, nil) do
        {^identity, version} -> {executable, version}
        _ -> {executable, nil}
      end
    else
      _ -> {nil, nil}
    end
  end

  # Runs on its own so the listener that asked never waits on it.
  def agent_version_seen(db, handle, executable, version) do
    Task.start(fn -> untested_agent_notice(db, handle, executable, version) end)
    :ok
  end

  defp untested_agent_notice(db, handle, executable, version) do
    tested = tested_agent_versions()

    unless version in tested do
      wake_id = "w_harklight_agent_untested_" <> digest([executable, version])

      prompt =
        "Harklight Agent compatibility heads-up: the installed harklight-agent #{version} " <>
          "at #{executable} is not yet verified with this Tightbeam release. " <>
          "Tested Agent versions: #{listed(tested)}. " <>
          "This is not a known failure. Harklight keeps working and nothing was stopped."

      report(db, handle, wake_id, "fyi", prompt)
    end
  catch
    kind, reason -> log_failure("untested Agent notice", kind, reason)
  end

  # One report per outage episode, to the conversation owner's Main. The
  # conversation's receiver is told separately, as before.
  def incompatibility_seen(db, handle, episode) do
    Task.start(fn -> incompatibility_notice(db, handle, episode) end)
    :ok
  end

  defp incompatibility_notice(db, handle, episode) do
    case DB.query(
           db,
           """
           SELECT h.sessionKey,o.error,o.operation,o.diagnostic
           FROM harklight_listener_outages o JOIN harklight_wake_handles h ON h.handle=o.handle
           WHERE o.handle=?1 AND o.episode=?2
           """,
           [handle, episode]
         ) do
      {:ok, [[session, error, operation, diagnostic]]} ->
        if kind = HarklightFailures.incompatibility(diagnostic) do
          {executable, version} = agent_version()
          version = version || "version unknown"
          executable = executable || "unknown path"

          prompt =
            "Harklight incompatibility report: listening for conversation #{handle} " <>
              "(session #{session}) stopped with #{error}, which indicates an incompatibility " <>
              "rather than an outage: #{kind}. " <>
              "Agent: harklight-agent #{version} at #{executable}. " <>
              "Server version: not reported to Tightbeam. " <>
              "Failing operation: #{operation || "unknown"}. " <>
              "Diagnostic: #{diagnostic}. " <>
              "Tested Agent versions: #{listed(tested_agent_versions())}. " <>
              "The conversation's receiver has its own notice; automatic recovery continues."

          report(db, handle, "w_harklight_incompatible_" <> episode, "blocker", prompt)
        end

      _ ->
        :ok
    end
  catch
    kind, reason -> log_failure("incompatibility notice", kind, reason)
  end

  defp report(db, handle, wake_id, class, prompt) do
    DB.transaction(db, fn txn ->
      with [] <- Txn.q(txn, "SELECT 1 FROM wakes WHERE wakeId=?1", [wake_id]),
           main when is_binary(main) <- main_session_in_txn(txn, handle) do
        wake =
          Wakes.schedule_in_txn(txn, %{
            wake_id: wake_id,
            session_key: main,
            origin: "process:tightbeam",
            class: class,
            due_at: System.system_time(:millisecond),
            prompt: prompt
          })

        Wakes.publish_change_in_txn(txn, "wake.scheduled", wake.wake_id)
      else
        nil -> Logger.warning("Harklight compatibility report has no active Main session.")
        _ -> :ok
      end
    end)
    |> case do
      {:ok, _} -> :ok
      {:error, reason} -> HarklightFailures.log_db_failure("compatibility report", reason)
    end
  end

  # The Main of the user who owns the conversation; failing that, the first
  # active Main session, as other organization-wide notices choose it.
  def main_session_in_txn(txn, handle) do
    owner_main =
      case Txn.q(
             txn,
             """
             SELECT s.ownerUserId FROM harklight_wake_handles h
             JOIN sessions s ON s.sessionKey=h.sessionKey WHERE h.handle=?1
             """,
             [handle]
           ) do
        [[owner]] when is_binary(owner) -> Org.personal_session_key(owner)
        _ -> nil
      end

    case owner_main && Org.get_in_txn(txn, owner_main) do
      %{state: "active"} ->
        owner_main

      _ ->
        case Txn.q(txn, """
             SELECT sessionKey FROM sessions WHERE kind='main' AND state='active'
             ORDER BY ownerUserId,sessionKey LIMIT 1
             """) do
          [[main]] -> main
          _ -> nil
        end
    end
  end

  defp listed([]), do: "none recorded in this package"
  defp listed(versions), do: Enum.join(versions, ", ")

  defp digest(parts) do
    :crypto.hash(:sha256, Enum.join(parts, "\n"))
    |> Base.encode16(case: :lower)
    |> binary_part(0, 40)
  end

  defp log_failure(step, :error, error),
    do: HarklightFailures.log_local_failure(step, HarklightFailures.local_class(error))

  defp log_failure(step, kind, _reason),
    do: HarklightFailures.log_local_failure(step, Atom.to_string(kind))
end
