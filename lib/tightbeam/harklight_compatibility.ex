defmodule Tightbeam.HarklightCompatibility do
  @moduledoc false
  # Tells the organization's Main when the installed Harklight Agent is not one
  # this Tightbeam release was tested with, and when a listener failure means
  # Tightbeam, the Agent and the Server disagree rather than an outage. Both are
  # reports only: nothing here holds back or slows Harklight.

  require Logger

  alias Tightbeam.{BaseDir, DB, HarklightAgent, HarklightFailures, LiveBaseRelease, Org, Wakes}
  alias Tightbeam.DB.Txn

  @releases "https://github.com/clickety-clacks/tightbeam/releases/download"

  # The Agent versions this Tightbeam release was tested with, and why none are
  # known when the statement cannot be read. The statement is the release's
  # compatibility.json asset, fetched once per release and kept in the base
  # dir. The Agent the package carries counts as tested without it.
  def tested_agent_versions do
    bundled = bundled_agent_versions()

    case statement() do
      {:ok, versions} -> {Enum.uniq(versions ++ bundled), nil}
      {:error, why} -> {bundled, why}
    end
  end

  defp statement do
    case release_tag() do
      nil ->
        {:error, "this Tightbeam is not a published release with a compatibility statement"}

      tag ->
        cache = Path.join([BaseDir.configured(), "harklight-compatibility", tag <> ".json"])

        with :error <- read_statement(cache),
             {:ok, body} <- fetch_statement(tag),
             {:ok, versions} <- decode_statement(body) do
          with :ok <- File.mkdir_p(Path.dirname(cache)), do: File.write(cache, body)
          {:ok, versions}
        else
          {:ok, versions} -> {:ok, versions}
          _ -> {:error, "no compatibility statement found for Tightbeam #{tag}"}
        end
    end
  end

  defp read_statement(path) do
    with {:ok, body} <- File.read(path),
         {:ok, versions} <- decode_statement(body) do
      {:ok, versions}
    else
      _ -> :error
    end
  end

  defp decode_statement(body) do
    with {:ok, %{"harklightAgent" => %{"supportedVersions" => versions}}} <- JSON.decode(body),
         true <- is_list(versions) do
      {:ok, Enum.filter(versions, &is_binary/1)}
    else
      _ -> :error
    end
  end

  defp fetch_statement(tag) do
    base = Application.get_env(:tightbeam, :harklight_compatibility_releases, @releases)
    url = "#{base}/#{URI.encode(tag, &URI.char_unreserved?/1)}/compatibility.json"

    ssl = [
      verify: :verify_peer,
      cacerts: :public_key.cacerts_get(),
      customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
    ]

    case :httpc.request(
           :get,
           {String.to_charlist(url), []},
           [ssl: ssl, timeout: 10_000, connect_timeout: 5_000, autoredirect: true],
           body_format: :binary
         ) do
      {:ok, {{_, 200, _}, _, body}} -> {:ok, body}
      _ -> :error
    end
  end

  # The packaged release's own tag, from the provenance it ships with.
  defp release_tag do
    case Application.get_env(:tightbeam, :harklight_release_tag) do
      nil -> provenance_tag()
      tag -> tag
    end
  end

  defp provenance_tag do
    with path when is_binary(path) <- package_file("release-provenance.json"),
         {:ok, body} <- File.read(path),
         {:ok, %{"tag" => tag}} when is_binary(tag) <- JSON.decode(body) do
      tag
    else
      _ -> nil
    end
  end

  defp bundled_agent_versions do
    with path when is_binary(path) <- package_file("libexec/harklight-agent.json"),
         {:ok, body} <- File.read(path),
         {:ok, %{"version" => version}} when is_binary(version) <- JSON.decode(body) do
      [version]
    else
      _ -> []
    end
  end

  defp package_file(name) do
    case LiveBaseRelease.provenance_path(Application.app_dir(:tightbeam)) do
      nil -> nil
      provenance -> Path.join(Path.dirname(provenance), name)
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
    {tested, why} = tested_agent_versions()

    unless version in tested do
      wake_id = "w_harklight_agent_untested_" <> digest([executable, version])

      prompt =
        "Harklight Agent compatibility heads-up: the installed harklight-agent #{version} " <>
          "at #{executable} is not yet verified with this Tightbeam release#{because(why)}. " <>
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
    Task.start(fn -> outage_incompatibility(db, handle, episode) end)
    :ok
  end

  defp outage_incompatibility(db, handle, episode) do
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
          incompatibility_report(db, handle, episode, %{
            session: session,
            state: "stopped with #{error}",
            kind: kind,
            operation: operation,
            diagnostic: diagnostic,
            closing: "The receiver has its own notice; automatic recovery continues."
          })
        end

      _ ->
        :ok
    end
  catch
    kind, reason -> log_failure("incompatibility notice", kind, reason)
  end

  # A following Agent retries a refused connection without stopping, so no
  # outage starts. The listener reports it once per reconnect episode.
  def reconnect_incompatibility_seen(db, handle, episode, kind, diagnostic) do
    Task.start(fn -> reconnect_incompatibility(db, handle, episode, kind, diagnostic) end)
    :ok
  end

  defp reconnect_incompatibility(db, handle, episode, kind, diagnostic) do
    sql = "SELECT sessionKey FROM harklight_wake_handles WHERE handle=?1"

    case DB.query(db, sql, [handle]) do
      {:ok, [[session]]} ->
        incompatibility_report(db, handle, episode, %{
          session: session,
          state: "keeps failing while the Agent reconnects",
          kind: kind,
          operation: "listen",
          diagnostic: diagnostic,
          closing: "The Agent keeps retrying; nothing has stopped the conversation."
        })

      _ ->
        :ok
    end
  catch
    kind, reason -> log_failure("incompatibility notice", kind, reason)
  end

  defp incompatibility_report(db, handle, episode, details) do
    {executable, version} = agent_version()
    version = version || "version unknown"
    executable = executable || "unknown path"

    prompt =
      "Harklight incompatibility report: listening for conversation #{handle} " <>
        "(session #{details.session}) #{details.state}, which indicates an incompatibility " <>
        "rather than an outage: #{details.kind}. " <>
        "Agent: harklight-agent #{version} at #{executable}. " <>
        "Server version: not reported to Tightbeam. " <>
        "Failing operation: #{details.operation || "unknown"}. " <>
        "Diagnostic: #{details.diagnostic}. " <>
        "Tested Agent versions: #{tested_line()}. " <> details.closing

    report(db, handle, "w_harklight_incompatible_" <> episode, "blocker", prompt)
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

  defp tested_line do
    {tested, why} = tested_agent_versions()
    listed(tested) <> because(why)
  end

  defp listed([]), do: "none"
  defp listed(versions), do: Enum.join(versions, ", ")

  defp because(nil), do: ""
  defp because(why), do: " (#{why})"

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
