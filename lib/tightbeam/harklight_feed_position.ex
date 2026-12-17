defmodule Tightbeam.HarklightFeedPosition do
  @moduledoc false

  alias Tightbeam.DB
  alias Tightbeam.DB.Txn

  # A conversation with messages from before protocol 2 that has never been
  # opened under it. Its first read is never a snapshot.
  @earlier_unopened_sql """
  (NOT EXISTS(SELECT 1 FROM harklight_feed_checkpoints c WHERE c.handle=h.handle)
   AND (h.lastCursor>0
     OR NOT EXISTS(SELECT 1 FROM harklight_wake_requests r WHERE r.handle=h.handle)
     OR EXISTS(
       SELECT 1 FROM harklight_wake_requests r
       LEFT JOIN harklight_send_operations o
         ON o.senderId=r.senderId AND o.messageId=r.messageId AND o.handle=r.handle AND o.state='bound'
       WHERE r.handle=h.handle AND COALESCE(
         CASE WHEN json_valid(o.payload) THEN json_extract(o.payload,'$.request.protocol') END,0)<>2)))
  """

  def earlier_unopened_sql, do: @earlier_unopened_sql

  # Account and scoped revisions are different. A scoped pending read gives
  # us the scoped revision and only the events the Server has not served.
  def want_scoped_resume_in_txn(txn, handle) do
    Txn.q(
      txn,
      "INSERT OR IGNORE INTO harklight_scoped_resumes(handle) VALUES(?1)",
      [handle]
    )
  end

  # Even an empty first read adopts open conversations under this declaration.
  # With no scoped checkpoint, their next scoped reader needs pending delivery.
  def adopt_shared_owners_in_txn(txn, account, owners) do
    Txn.q(
      txn,
      """
      INSERT OR IGNORE INTO harklight_scoped_resumes(handle)
      SELECT h.handle FROM harklight_wake_handles h
      JOIN harklight_send_operations o ON o.opId=(
        SELECT first.opId FROM harklight_send_operations first
        WHERE first.handle=h.handle AND first.state='bound' ORDER BY first.createdAt,first.opId LIMIT 1
      )
      WHERE h.state IN ('active','unavailable') AND h.lastCursor=0
        AND COALESCE(json_extract(o.payload,'$.account'),'')=?1
        AND json_extract(o.payload,'$.request.protocol')=2
        AND EXISTS(SELECT 1 FROM json_each(?2) WHERE value=o.senderId)
        AND NOT EXISTS(SELECT 1 FROM harklight_feed_checkpoints c WHERE c.handle=h.handle)
        AND NOT #{@earlier_unopened_sql}
      """,
      [account, JSON.encode!(owners)]
    )
  end

  # An expired position is recorded with the wish, so that a position which has
  # moved since is followed instead.
  def want_pending_open_in_txn(txn, handle),
    do:
      Txn.q(
        txn,
        """
        INSERT OR IGNORE INTO harklight_pending_opens(handle,expired)
        VALUES(?1,(SELECT rev FROM harklight_feed_checkpoints WHERE handle=?1))
        """,
        [handle]
      )

  def start(db, handle, pending_open?, check \\ fn _txn -> :ok end) do
    if pending_open? do
      pending_start(db, handle, check)
    else
      case DB.query(
             db,
             """
             SELECT c.rev,p.handle IS NOT NULL FROM harklight_wake_handles h
             LEFT JOIN harklight_feed_checkpoints c ON c.handle=h.handle
             LEFT JOIN harklight_scoped_resumes p ON p.handle=h.handle
             WHERE h.handle=?1
             """,
             [handle]
           ) do
        {:ok, [[_, 1]]} -> pending_start(db, handle, check)
        {:ok, [[rev, 0]]} when is_integer(rev) -> {:ok, {:after, rev, :agent_recovers}}
        {:ok, _} -> {:ok, :snapshot}
        error -> error
      end
    end
  end

  defp pending_start(db, handle, check) do
    DB.transaction(db, fn txn ->
      :ok = check.(txn)
      feed_start_in_txn(txn, handle)
    end)
  end

  # How a feed starts is decided here only.
  defp feed_start_in_txn(txn, handle) do
    # An explicit retry of a stopped open prepares afresh.
    Txn.q(
      txn,
      "UPDATE harklight_pending_opens SET rev=NULL,token=NULL,resumed=0,stopped=0 WHERE handle=?1 AND stopped=1",
      [handle]
    )

    [[rev, earlier_unopened, from_account]] =
      Txn.q(
        txn,
        """
        SELECT c.rev,#{@earlier_unopened_sql},p.handle IS NOT NULL
        FROM harklight_wake_handles h
        LEFT JOIN harklight_feed_checkpoints c ON c.handle=h.handle
        LEFT JOIN harklight_scoped_resumes p ON p.handle=h.handle
        WHERE h.handle=?1
        """,
        [handle]
      )

    # The position that expired is no longer the position, as after a rollback to
    # a version whose Agent recovered by itself.
    Txn.q(
      txn,
      "DELETE FROM harklight_pending_opens WHERE handle=?1 AND token IS NULL AND expired IS NOT NULL AND expired IS NOT ?2",
      [handle, rev]
    )

    if earlier_unopened == 1, do: want_pending_open_in_txn(txn, handle)

    # What an Agent and Server without the pending read do instead, as long as
    # nothing was prepared: an expired position keeps the Agent's own recovery, a
    # new conversation starts from a snapshot, and an old one stays unopened.
    older =
      cond do
        from_account == 1 -> nil
        is_integer(rev) -> {:after, rev, :agent_recovers}
        earlier_unopened == 1 -> nil
        true -> :snapshot
      end

    case Txn.q(txn, "SELECT rev,token FROM harklight_pending_opens WHERE handle=?1", [handle]) do
      [[open_rev, token]] when is_binary(token) -> {:pending, {open_rev, token}, nil}
      [] when from_account == 1 -> {:pending, {nil, nil}, nil}
      [] when is_integer(rev) -> {:after, rev}
      _ -> {:pending, {nil, nil}, older}
    end
  end

  # The token is stored before anything is served under it, and once only.
  def pending_open_in_txn(txn, handle, {:prepared, rev, token}, _notify) do
    Txn.q(
      txn,
      """
      INSERT INTO harklight_pending_opens(handle,rev,token) VALUES(?1,?2,?3)
      ON CONFLICT(handle) DO UPDATE SET rev=excluded.rev,token=excluded.token,resumed=0
      WHERE token IS NULL
      """,
      [handle, rev, token]
    )

    [[rev, token]] =
      Txn.q(txn, "SELECT rev,token FROM harklight_pending_opens WHERE handle=?1", [handle])

    {:ok, rev, token}
  end

  def pending_open_in_txn(txn, handle, {:resuming, token}, _notify) do
    [[resumed]] =
      Txn.q(txn, "SELECT resumed FROM harklight_pending_opens WHERE handle=?1 AND token=?2", [
        handle,
        token
      ])

    Txn.q(txn, "UPDATE harklight_pending_opens SET resumed=1 WHERE handle=?1", [handle])
    {:ok, resumed == 1}
  end

  # A rejected token may be replaced only if it never served anything.
  def pending_open_in_txn(txn, handle, {:rejected, token, false}, _notify) do
    Txn.q(
      txn,
      "UPDATE harklight_pending_opens SET rev=NULL,token=NULL,resumed=0 WHERE handle=?1 AND token=?2",
      [handle, token]
    )

    :unserved
  end

  def pending_open_in_txn(txn, handle, {:rejected, token, true}, on_stop) do
    now = System.system_time(:millisecond)

    Txn.q(txn, "UPDATE harklight_pending_opens SET stopped=1 WHERE handle=?1 AND token=?2", [
      handle,
      token
    ])

    Txn.q(
      txn,
      "UPDATE harklight_wake_handles SET state='unavailable',lastError='pending_token_invalid',updatedAt=?2 WHERE handle=?1 AND state<>'complete'",
      [handle, now]
    )

    on_stop.(txn, handle, token, now)
    :stopped
  end
end
