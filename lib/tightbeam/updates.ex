defmodule Tightbeam.Updates do
  @moduledoc """
  The sentinel every installation runs to hear about new Tightbeam releases.

  `tightbeam/updates` ships in the release, not in a learned bundle, so an upgraded
  installation has it without `identity relearn`. Its program (`tightbeam
  watch-updates`) compares the latest published release with this gateway's version
  and posts `tightbeam/updates/available`, keyed by the new version. Filing that
  fact and scheduling the wake for each administrator's Main are one transaction,
  and the key files a version once, so a crash or a restart neither loses nor
  repeats a wake. It only notifies.
  """

  alias Tightbeam.{BuildStamp, Wakes}
  alias Tightbeam.DB.Txn

  @bundle "tightbeam"
  @name "updates"
  @event "tightbeam/updates/available"
  @upgrade_guide "https://github.com/clickety-clacks/tightbeam/blob/main/docs/UPGRADE.md"

  @doc "The sentinel's declaration; none when no release feed is configured."
  @spec sentinels() :: [map()]
  def sentinels do
    case Application.get_env(:tightbeam, :update_feed_url) do
      nil ->
        []

      feed_url ->
        [
          %{
            bundle: @bundle,
            name: @name,
            qualified: "#{@bundle}/#{@name}",
            command_path: Application.app_dir(:tightbeam, "priv/sentinels/updates"),
            release: running_version(),
            requires: [],
            events: [
              %{
                name: "available",
                qualified: @event,
                description: "A Tightbeam release newer than this gateway was published.",
                details: [
                  %{name: "version", description: "The new version, such as 0.1.18+8571."},
                  %{name: "url", description: "The release's page."}
                ]
              }
            ],
            env: %{
              "TIGHTBEAM_RUNNING_VERSION" => running_version(),
              "TIGHTBEAM_UPDATE_FEED_URL" => feed_url
            }
          }
        ]
    end
  end

  @doc "Whether `qualified` names the shipped sentinel, which needs no identity (git) read."
  @spec sentinel?(String.t()) :: boolean()
  def sentinel?(qualified), do: Enum.any?(sentinels(), &(&1.qualified == qualified))

  @doc """
  Refuse the event while `pid` is alive, replacing any earlier hold; nil holds nothing.
  The gateway holds it while it installs its adapters at start: after an upgrade that
  changes one, Main cannot run a turn before that, and the wake would be spent on a
  failed turn. Ending with the process, a hold cannot outlast an install that is killed.
  """
  @spec hold_while(pid() | nil) :: :ok
  def hold_while(pid), do: :persistent_term.put({__MODULE__, :holder}, pid)

  @doc """
  Refuse the event while it is held or no administrator has an active Main, so the
  sentinel posts it again once there is someone to wake.
  """
  @spec admission(Txn.t(), map()) :: :ok | {:error, map()}
  def admission(%Txn{} = txn, %{kind: @event}) do
    cond do
      held?() ->
        {:error,
         %{code: "gateway_starting", message: "the gateway is still installing its adapters"}}

      mains(txn) == [] ->
        {:error, %{code: "no_main", message: "no administrator has an active Main to wake"}}

      true ->
        :ok
    end
  end

  def admission(_txn, _input), do: :ok

  defp held? do
    holder = :persistent_term.get({__MODULE__, :holder}, nil)
    is_pid(holder) and Process.alive?(holder)
  end

  @doc "Wake each administrator's Main about a newly filed release."
  @spec wake_in_txn(Txn.t(), map()) :: :ok
  def wake_in_txn(%Txn{} = txn, %{kind: @event, payload: %{"version" => version, "url" => url}}) do
    for main <- mains(txn) do
      Wakes.schedule_in_txn(txn, %{
        session_key: main,
        origin: "process:tightbeam",
        prompt: prompt(version, url),
        due_at: System.system_time(:millisecond),
        sender_scheduled: true
      })
    end

    :ok
  end

  def wake_in_txn(_txn, _fact), do: :ok

  # Administrators are the users who can upgrade the gateway.
  defp mains(txn) do
    for [main] <-
          Txn.q(
            txn,
            "SELECT s.sessionKey FROM sessions s JOIN users u ON u.userId = s.ownerUserId " <>
              "WHERE u.isAdmin = 1 AND s.state = 'active' " <>
              "AND s.sessionKey = 'agent:main:clawline:' || u.userId || ':main' " <>
              "ORDER BY u.createdAt, u.userId"
          ),
        do: main
  end

  defp prompt(version, url) do
    """
    Tightbeam #{version} is available. This gateway runs #{running_version()}.
    Release: #{url}

    To upgrade an installation made by `tightbeam setup`, run the command for how it was installed:
    - npx: `npx tightbeam@latest`
    - Homebrew: `brew upgrade tightbeam`
    A full installation asks for sudo, so the user runs the command in their own terminal. With Homebrew it also needs `tightbeam upgrade` afterwards.
    For any other installation, and for details, see #{@upgrade_guide}.

    Nothing has been installed. Upgrading restarts Tightbeam, so tell the user and upgrade only when they ask.
    """
  end

  # A build made without git history has no number; the sentinel then reports that it
  # cannot compare versions.
  defp running_version, do: "#{Application.spec(:tightbeam, :vsn)}+#{BuildStamp.build()}"
end
