defmodule Tightbeam.HarklightConnection do
  @moduledoc """
  An install that used the Harklight Agent's default directories before
  Tightbeam had its own gets that connection copied into `<base>/harklight`
  before any Agent child starts. The originals are only read. The copied
  identity's `enrollment.json` marks the copy done, and it is put in place
  last, so a failed or partial copy is made again at the next start.
  """

  alias Tightbeam.DB

  require Logger

  def adopt(db, base_dir) do
    root = Path.join(base_dir, "harklight")

    if is_nil(System.get_env("HARKLIGHT_IDENTITY_DIR")) and
         not File.exists?(Path.join(root, "identity/enrollment.json")) and
         used_default_connection?(db) do
      copy(root)
    end

    :ok
  rescue
    error ->
      Logger.error(
        "Harklight connection was not copied into #{Path.join(base_dir, "harklight")}; " <>
          "the gateway will try again at its next start: #{Exception.message(error)}"
      )

      :ok
  end

  # A send on the default connection or on an account without an identity of
  # its own, or a conversation followed with no send, used those directories.
  defp used_default_connection?(db) do
    {:ok, accounts} =
      DB.query(
        db,
        "SELECT DISTINCT json_extract(payload,'$.account') FROM harklight_send_operations"
      )

    {:ok, followed} =
      DB.query(db, """
      SELECT 1 FROM harklight_wake_handles h
      WHERE NOT EXISTS (SELECT 1 FROM harklight_send_operations s WHERE s.handle=h.handle)
      LIMIT 1
      """)

    followed != [] or Enum.any?(accounts, fn [account] -> default_identity?(account) end)
  end

  # Read from configuration: HarklightAccounts is a higher layer than this one.
  defp default_identity?(nil), do: true

  defp default_identity?(account) do
    case Application.get_env(:tightbeam, :harklight_accounts, %{}) do
      %{^account => %{} = settings} -> not Map.has_key?(settings, "HARKLIGHT_IDENTITY_DIR")
      _ -> false
    end
  end

  defp copy(root) do
    {identity, state_root} = agent_defaults(:os.type())
    enrollment = Path.join(identity, "enrollment.json")

    if File.exists?(enrollment) do
      %{"device_id" => device_id} = enrollment |> File.read!() |> JSON.decode!()
      File.mkdir_p!(root)
      File.chmod!(root, 0o700)

      # A configured state directory stays in use, so only a default moves.
      if is_nil(System.get_env("HARKLIGHT_AGENT_STATE_DIR")) do
        scope = :sha256 |> :crypto.hash(device_id) |> Base.encode16(case: :lower)
        journal = Path.join(state_root, scope)

        if File.dir?(journal) do
          destination = Path.join([root, "state", scope])
          File.mkdir_p!(Path.dirname(destination))
          File.chmod!(Path.dirname(destination), 0o700)
          # Unused until the identity is in place, so a leftover is replaced.
          File.rm_rf!(destination)
          place!(journal, destination)
        end
      end

      place!(identity, Path.join(root, "identity"))
      Logger.info("Copied the Harklight connection from #{identity} into #{root}")
    end
  end

  # The Agent's own default locations.
  defp agent_defaults({:unix, :darwin}) do
    state = Path.join(System.fetch_env!("HOME"), "Library/Application Support/Harklight/Agent")
    {Path.join(state, "identity"), state}
  end

  defp agent_defaults(_linux) do
    home = System.fetch_env!("HOME")
    data = System.get_env("XDG_DATA_HOME")

    data =
      if data && Path.type(data) == :absolute, do: data, else: Path.join(home, ".local/share")

    state = System.get_env("XDG_STATE_HOME") || Path.join(home, ".local/state")
    {Path.join(data, "harklight-agent/identity"), Path.join(state, "harklight-agent")}
  end

  defp place!(source, destination) do
    partial = destination <> ".partial"
    File.rm_rf!(partial)
    copy_tree!(source, partial)
    File.rename!(partial, destination)
  end

  # File.cp! keeps each file's mode; directories are given their source's.
  defp copy_tree!(source, destination) do
    case File.stat!(source) do
      %{type: :directory, mode: mode} ->
        File.mkdir!(destination)
        File.chmod!(destination, Bitwise.band(mode, 0o777))

        for name <- File.ls!(source),
            do: copy_tree!(Path.join(source, name), Path.join(destination, name))

      _ ->
        File.cp!(source, destination)
    end
  end
end
