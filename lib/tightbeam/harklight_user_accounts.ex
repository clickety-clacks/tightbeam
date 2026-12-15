defmodule Tightbeam.HarklightUserAccounts do
  @moduledoc false

  alias Tightbeam.{BaseDir, DB, HarklightAccounts, Id, Org}
  alias Tightbeam.DB.Txn

  @uuid4 ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/

  def ensure_schema(db) do
    DB.execute(db, """
    CREATE TABLE IF NOT EXISTS harklight_user_accounts (
      ownerUserId TEXT NOT NULL REFERENCES users(userId),
      name TEXT NOT NULL,
      connectionRef TEXT NOT NULL UNIQUE,
      server TEXT NOT NULL,
      connected INTEGER NOT NULL DEFAULT 0,
      PRIMARY KEY (ownerUserId, name)
    );
    CREATE TABLE IF NOT EXISTS harklight_user_defaults (
      ownerUserId TEXT PRIMARY KEY REFERENCES users(userId),
      connectionRef TEXT NOT NULL
    );
    """)
  end

  def set_default_command(db, owner, params) when is_binary(owner) do
    cond do
      params[:clear] ->
        store_default(db, owner, nil, nil)

      params[:ambient] ->
        store_default(db, owner, "", nil)

      true ->
        case select(db, owner, params[:account]) do
          {:ok, nil} -> unknown_account()
          {:ok, reference} -> store_default(db, owner, reference, params.account)
          {:error, _} -> unavailable()
        end
    end
  end

  def set_default_command(_db, _owner, _params), do: owner_required()

  def route_request(db, owner, call, run) do
    case route(db, owner, call) do
      {:ok, nil} -> run.(call)
      {:ok, reference} -> run.(put_in(call.params[:account], reference))
      {:error, :unknown_account} -> unknown_account()
      {:error, _} -> unavailable()
    end
  end

  defp route(db, owner, %{params: %{account: name}}) when is_binary(name) and name != "" do
    case select(db, owner, name) do
      {:ok, nil} ->
        # An internal reference is usable only after the owner's name lookup.
        if valid_reference?(name), do: {:error, :unknown_account}, else: {:ok, nil}

      result ->
        result
    end
  end

  defp route(_db, _owner, %{params: %{ambient_account: true}}), do: {:ok, nil}
  defp route(_db, _owner, %{params: %{account: ""}}), do: {:ok, nil}

  defp route(_db, _owner, %{params: %{harklight_session: handle}})
       when is_binary(handle) and handle != "new",
       do: {:ok, nil}

  defp route(_db, _owner, %{params: %{handle: handle}}) when is_binary(handle), do: {:ok, nil}
  defp route(db, owner, _call) when is_binary(owner), do: default(db, owner)
  defp route(_db, _owner, _call), do: {:ok, nil}

  defp store_default(db, owner, reference, name) do
    case set_default(db, owner, reference) do
      {:ok, _} -> %{account: name, ambient: reference == ""}
      {:error, _} -> unavailable()
    end
  end

  defp select(_db, _owner, name) when not is_binary(name), do: {:ok, nil}

  defp select(db, owner, name) do
    if Map.has_key?(HarklightAccounts.configured(), name) do
      {:ok, name}
    else
      case name do
        "user:" <> alias_name -> resolve(db, owner, alias_name)
        _ -> resolve(db, owner, name)
      end
    end
  end

  def owner_required,
    do: %{code: "harklight_owner_required", message: "A Tightbeam user is required."}

  defp unknown_account,
    do: %{code: "harklight_account_unknown", message: "No Harklight connection has that name."}

  def unavailable,
    do: %{
      code: "harklight_account_unavailable",
      message: "Could not read or save the Harklight connection."
    }

  @doc "Reserve a stable Agent identity for this owner's enrollment, reusing a same-Server attempt."
  def reserve(db, owner, name, requested_server, default_server) do
    DB.transaction(db, fn txn ->
      reference = "user:" <> Id.uuid4()

      Txn.q(
        txn,
        """
        INSERT INTO harklight_user_accounts(ownerUserId,name,connectionRef,server)
        VALUES (?1,?2,?3,COALESCE(?4,?5))
        ON CONFLICT(ownerUserId,name) DO UPDATE SET
          connectionRef=excluded.connectionRef,
          server=COALESCE(?4,harklight_user_accounts.server),
          connected=0
        WHERE harklight_user_accounts.connected=-1
        """,
        [owner, name, reference, requested_server, default_server]
      )

      [[reference, server, connected]] = Txn.q(txn, lookup_sql(), [owner, name])
      %{reference: reference, server: server, connected?: connected == 1}
    end)
  end

  @doc "Publish the reserved connection after Harklight Agent finishes enrollment."
  def connected(db, owner, reference) do
    DB.query(
      db,
      "UPDATE harklight_user_accounts SET connected=1 WHERE ownerUserId=?1 AND connectionRef=?2",
      [owner, reference]
    )
  end

  def mark_ended(db, owner, reference) do
    DB.query(
      db,
      """
      UPDATE harklight_user_accounts SET connected=-1
      WHERE ownerUserId=?1 AND connectionRef=?2 AND connected=0
      """,
      [owner, reference]
    )
  end

  def enrollment(db, owner, name) do
    case DB.query(db, lookup_sql(), [owner, name]) do
      {:ok, [[reference, server, state]]} ->
        {:ok, %{reference: reference, server: server, connected?: state == 1}}

      {:ok, []} ->
        {:ok, nil}

      error ->
        error
    end
  end

  defp lookup_sql,
    do:
      "SELECT connectionRef,server,connected FROM harklight_user_accounts WHERE ownerUserId=?1 AND name=?2"

  @doc "Authorize a resolved route before using a user-owned Agent identity."
  def authorize(db, call, account) do
    if valid_reference?(account) and not Map.has_key?(HarklightAccounts.configured(), account) do
      case DB.query(
             db,
             "SELECT ownerUserId FROM harklight_user_accounts WHERE connectionRef=?1 AND connected=1",
             [account]
           ) do
        {:ok, [[owner]]} ->
          if owner == caller_owner(db, call),
            do: :ok,
            else: {:error, "harklight_account_owner_mismatch"}

        {:ok, []} ->
          {:error, "harklight_account_unknown"}

        {:error, _} ->
          {:error, "harklight_account_unavailable"}
      end
    else
      :ok
    end
  end

  def authorize_handle(db, call, handle) do
    with {:ok, account} <- HarklightAccounts.for_handle(db, handle),
         do: authorize(db, call, account)
  end

  defp caller_owner(db, %{principal: {:session, session_key}}) do
    case Org.get(db, session_key) do
      %{state: "active", owner_user_id: owner} -> owner
      _ -> nil
    end
  end

  defp caller_owner(_db, %{principal: {:user, owner}}), do: owner
  defp caller_owner(_db, _call), do: nil

  def connected_references(db) do
    with {:ok, rows} <-
           DB.query(
             db,
             "SELECT connectionRef FROM harklight_user_accounts WHERE connected=1 ORDER BY connectionRef"
           ) do
      {:ok, Enum.map(rows, &hd/1)}
    end
  end

  defp resolve(db, owner, name) do
    DB.query(
      db,
      """
      SELECT connectionRef FROM harklight_user_accounts
      WHERE ownerUserId=?1 AND name=?2 AND connected=1
      """,
      [owner, name]
    )
    |> resolved_reference()
  end

  defp default(db, owner) do
    DB.query(db, "SELECT connectionRef FROM harklight_user_defaults WHERE ownerUserId=?1", [owner])
    |> resolved_reference()
  end

  defp set_default(db, owner, nil) do
    DB.query(db, "DELETE FROM harklight_user_defaults WHERE ownerUserId=?1", [owner])
  end

  defp set_default(db, owner, reference) do
    DB.query(
      db,
      """
      INSERT INTO harklight_user_defaults(ownerUserId,connectionRef) VALUES (?1,?2)
      ON CONFLICT(ownerUserId) DO UPDATE SET connectionRef=excluded.connectionRef
      """,
      [owner, reference]
    )
  end

  defp resolved_reference({:ok, [[reference]]}), do: {:ok, reference}
  defp resolved_reference({:ok, []}), do: {:ok, nil}
  defp resolved_reference({:error, reason}), do: {:error, reason}

  # A resolved reference identifies the Agent directories for its entire
  # lifetime, even when the user's current default changes.
  def agent_env(reference, base_dir \\ BaseDir.configured()) do
    if valid_reference?(reference) do
      "user:" <> id = reference
      {:ok, directories(base_dir, id)}
    else
      :unrecognized
    end
  end

  defp valid_reference?("user:" <> id), do: Regex.match?(@uuid4, id)
  defp valid_reference?(_), do: false

  defp directories(base_dir, id) do
    root = Path.join([base_dir, "harklight", "user-connections", id])

    [
      {"HARKLIGHT_IDENTITY_DIR", Path.join(root, "identity")},
      {"HARKLIGHT_AGENT_STATE_DIR", Path.join(root, "state")},
      {"HARKLIGHT_CA_FILE", nil},
      {"HARKLIGHT_DEVICE_PORT", nil},
      {"HARKLIGHT_ACCOUNT", nil}
    ]
  end
end
