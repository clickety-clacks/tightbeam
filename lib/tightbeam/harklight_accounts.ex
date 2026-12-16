defmodule Tightbeam.HarklightAccounts do
  @moduledoc """
  Named Harklight connections.

  The default connection is the gateway's own environment, as before. Each
  named account is a set of environment settings for the Harklight Agent
  (for example `HARKLIGHT_IDENTITY_DIR`, `HARKLIGHT_CA_FILE`,
  `HARKLIGHT_DEVICE_PORT` and `HARKLIGHT_AGENT_STATE_DIR`), configured as a
  JSON object in `TIGHTBEAM_HARKLIGHT_ACCOUNTS`. A `null` value removes the
  inherited variable for that account.

  A send names its account, or uses the default. The saved send keeps that
  name, so every later command for the message or its conversation, and the
  conversation's listener, runs the Agent with the same account.
  """

  alias Tightbeam.{DB, HarklightFailures}
  alias Tightbeam.DB.Txn

  # The account of a conversation is the account of the sends bound to it.
  @handle_account_sql """
  SELECT json_extract(payload,'$.account') FROM harklight_send_operations
  WHERE handle=?1 AND state='bound'
  ORDER BY createdAt LIMIT 1
  """

  def configured, do: Application.get_env(:tightbeam, :harklight_accounts, %{})

  def names, do: configured() |> Map.keys() |> Enum.sort()

  @doc "The explicit account or the installation preference for a new send or bare item."
  def selected(%{ambient_account: true}), do: nil
  def selected(%{account: ""}), do: nil

  def selected(params),
    do: params[:account] || Application.get_env(:tightbeam, :harklight_default_account)

  @doc "The Agent environment for an account; `nil` is the default connection."
  def env(nil), do: {:ok, []}

  def env(name) do
    case Map.fetch(configured(), name) do
      {:ok, settings} when is_map(settings) ->
        {:ok, Enum.map(settings, fn {key, value} -> {key, env_value(value)} end)}

      _ ->
        case Tightbeam.HarklightUserAccounts.agent_env(name) do
          {:ok, settings} -> {:ok, settings}
          :unrecognized -> {:error, "harklight_account_unknown"}
        end
    end
  end

  @doc """
  The environment an Agent call runs with. When neither the gateway nor the
  account configures an identity directory, Tightbeam supplies its own
  identity and state directories under its base directory. What an account
  says wins, including `null`. `HARKLIGHT_API_VERSION` is always Tightbeam's
  own (`api_version/0`). These are set per call and are not exported to
  sessions.
  """
  def agent_env(account) do
    with {:ok, settings} <- env(account) do
      own =
        if List.keymember?(settings, "HARKLIGHT_IDENTITY_DIR", 0),
          do: [],
          else: own_directories()

      {:ok,
       own
       |> Map.new()
       |> Map.merge(Map.new(settings))
       |> Map.put("HARKLIGHT_API_VERSION", api_version())
       |> Map.to_list()}
    end
  end

  # The Harklight API version Tightbeam's code and guidance are written for.
  # Every Agent call declares it through `HARKLIGHT_API_VERSION`, so a newer
  # bundled Agent still reads and writes the shape this release understands.
  # Move it only together with the code and guidance for the new shape.
  @api_version_file Path.expand("../../priv/harklight-api-version", __DIR__)
  @external_resource @api_version_file
  @api_version @api_version_file |> File.read!() |> String.trim()

  @doc "The Harklight API version this Tightbeam speaks."
  def api_version, do: @api_version

  defp own_directories do
    if System.get_env("HARKLIGHT_IDENTITY_DIR") do
      []
    else
      root = Path.join(Tightbeam.BaseDir.configured(), "harklight")
      state = System.get_env("HARKLIGHT_AGENT_STATE_DIR") || Path.join(root, "state")

      [
        {"HARKLIGHT_IDENTITY_DIR", Path.join(root, "identity")},
        {"HARKLIGHT_AGENT_STATE_DIR", state}
      ]
    end
  end

  defp env_value(nil), do: nil
  defp env_value(value) when is_binary(value), do: value
  defp env_value(value), do: to_string(value)

  @doc "The account a conversation's sends went out on, or a fallback for an unbound handle."
  def for_handle(db, handle, fallback \\ nil)

  def for_handle(_db, handle, fallback) when not is_binary(handle), do: {:ok, fallback}

  def for_handle(db, handle, fallback) do
    case DB.query(db, @handle_account_sql, [handle]) do
      {:ok, [[account]]} ->
        {:ok, account}

      {:ok, []} ->
        {:ok, fallback}

      {:error, reason} ->
        HarklightFailures.log_db_failure("account lookup", reason)
        {:error, "harklight_account_unavailable"}
    end
  end

  def for_handle_in_txn(%Txn{} = txn, handle) do
    case Txn.q(txn, @handle_account_sql, [handle]) do
      [[account]] -> account
      [] -> nil
    end
  end

  @doc """
  The shell prefix that runs `tightbeam harklight-agent` with an account's settings, for
  a command an agent is told to run itself. Empty for the default connection.
  """
  def shell_env_prefix(account) do
    case env(account) do
      {:ok, [_ | _] = settings} ->
        {unset, set} = Enum.split_with(settings, fn {_key, value} -> is_nil(value) end)

        "env " <>
          Enum.map_join(unset ++ set, " ", fn
            {key, nil} -> "-u " <> key
            {key, value} -> key <> "=" <> shell_quote(value)
          end) <> " "

      _ ->
        ""
    end
  end

  defp shell_quote(value), do: "'" <> String.replace(value, "'", ~S('\'')) <> "'"

  @doc "The account of the conversation a saved handoff receipt belongs to."
  def for_receipt(db, op_id) do
    case DB.query(
           db,
           """
           SELECT d.handle FROM harklight_handoff_receipts r
           JOIN harklight_wake_deliveries d ON d.wakeId=r.wakeId
           WHERE r.opId=?1
           """,
           [op_id]
         ) do
      {:ok, [[handle] | _]} ->
        for_handle(db, handle)

      {:ok, []} ->
        {:ok, nil}

      {:error, reason} ->
        HarklightFailures.log_db_failure("receipt account lookup", reason)
        {:error, "harklight_account_unavailable"}
    end
  end

  @doc "Runner options for a conversation's account."
  def handle_opts(db, opts, handle) do
    with {:ok, account} <- for_handle(db, handle), do: {:ok, put(opts, account)}
  end

  def put(opts, account), do: Keyword.put(opts, :harklight_account, account)
end
