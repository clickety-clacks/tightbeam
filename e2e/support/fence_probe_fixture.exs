# Loaded only by the package's release eval; never by the source Mix runtime.
alias Tightbeam.{DB, Schema}
alias Tightbeam.DB.Txn
alias Tightbeam.HarnessHealth.FenceProbe

{:ok, _} = Application.ensure_all_started(:exqlite)
{:ok, _} = Application.ensure_all_started(:crypto)
Application.put_env(:tightbeam, :provider_accounts_enabled, true)
{:ok, db} = DB.start_link(path: ":memory:", name: :e2e_fence_probe_fixture)

try do
  :ok = Schema.ensure_all(db)

  {:ok, :ok} =
    DB.transaction(db, fn txn ->
      Txn.q(txn, """
      INSERT INTO provider_accounts
        (id,host,provider,harness,label,kind,slot,loginState,loginReason,
         identityReason,enabled,updatedAt,rowVersion)
      VALUES ('e2e-account','e2e-host','openai','codex','Fixture','subscription',
              'shared','signed_in','ok','not_checked',1,1,1)
      """)

      Txn.q(txn, """
      INSERT INTO harness_park_fences (adapterKey,requestedAt,generation)
      VALUES ('codex:shared@e2e-host',1,'e2e-generation')
      """)

      Txn.q(txn, """
      INSERT INTO account_route_parks (adapterKey) VALUES ('codex:shared@e2e-host')
      """)

      Txn.q(txn, """
      INSERT INTO account_recovery_due (accountId,requestedAt) VALUES ('e2e-account',1)
      """)

      for {key, model} <- [{"e2e-a", "model-a"}, {"e2e-b", "model-b"}, {"e2e-c", "model-c"}] do
        Txn.q(
          txn,
          """
          INSERT INTO sessions
            (sessionKey,displayName,ownerUserId,origin,archetype,identityName,
             harness,provider,model,thinkingLevel,host,createdAt,updatedAt)
          VALUES (?1,'Fixture','e2e-user','user:e2e-user','default','default',
                  'codex','openai',?2,'medium','e2e-host',1,1)
          """,
          [key, model]
        )
      end

      :ok
    end)

  add_turn = fn key, status ->
    {:ok, []} =
      DB.query(
        db,
        """
        INSERT INTO turns (sessionKey,messageId,origin,prompt,status,createdAt)
        VALUES (?1,?1 || '-' || ?2,'process:e2e','synthetic work',?2,1)
        """,
        [key, status]
      )
  end

  claim = fn expected ->
    {:ok, [check]} = DB.transaction(db, &FenceProbe.claim_due_in_txn(&1, 2))

    if check.route["model"] != expected do
      raise "expected #{expected}, got #{inspect(check.route)}"
    end

    # A claim owns a run token; remove it to make the next independent claim due.
    {:ok, []} = DB.query(db, "DELETE FROM account_fence_probe_runs")
  end

  # A running-only session sorts after the idle session; it must not jump ahead.
  add_turn.("e2e-b", "running")
  claim.("model-a")

  # Queued work wins over both idle and running-only sessions.
  add_turn.("e2e-c", "queued")
  claim.("model-c")

  # Two queued sessions retain the session-key tie-break, regardless of insertion order.
  add_turn.("e2e-a", "queued")
  claim.("model-a")

  IO.puts("fence-probe-selection: verified")
after
  GenServer.stop(db)
end
