defmodule Tightbeam.VerifiedAccountGroups do
  @moduledoc "Verified membership bound to committed provider logins. Never reads credentials."
  alias Tightbeam.{DB, Id}
  alias Tightbeam.DB.Txn

  def ensure_schema(db) do
    :ok =
      DB.execute(db, """
      CREATE TABLE IF NOT EXISTS verified_provider_identities (
        provider TEXT NOT NULL, identityKey TEXT NOT NULL, groupId TEXT NOT NULL UNIQUE,
        PRIMARY KEY (provider, identityKey)
      );
      CREATE TABLE IF NOT EXISTS verified_login_evidence (
        accountId TEXT PRIMARY KEY REFERENCES provider_accounts(id),
        signedInAt INTEGER NOT NULL, groupId TEXT NOT NULL
      );
      CREATE TABLE IF NOT EXISTS account_membership_attestations (
        id TEXT PRIMARY KEY, confirmedBy TEXT NOT NULL, confirmedAt INTEGER NOT NULL,
        confirmation TEXT NOT NULL CHECK (confirmation IN ('same_account', 'standalone')),
        withdrawnAt INTEGER
      );
      CREATE TABLE IF NOT EXISTS account_membership_members (
        attestationId TEXT NOT NULL REFERENCES account_membership_attestations(id),
        accountId TEXT NOT NULL REFERENCES provider_accounts(id), signedInAt INTEGER,
        PRIMARY KEY (attestationId, accountId)
      );
      """)

    Tightbeam.AllowanceBindings.ensure_schema(db)
  end

  def firehose_sources, do: [{:transaction, "accounts.verified_groups.changed"}]

  # Compare the authorized projection inside its mutation transaction. Publish
  # only through the existing post-COMMIT outbox, never before state is visible.
  def transaction(db, fun, hub \\ Tightbeam.Firehose.Hub) do
    DB.transaction(db, fn txn ->
      before = project(txn)
      result = fun.(txn)

      {groups, _} = membership(txn)
      Tightbeam.AllowanceBindings.reconcile_in_txn(txn, groups)

      if project(txn) != before do
        now = System.system_time(:millisecond)

        Tightbeam.Firehose.Publisher.source_invalidation_in_txn(
          txn,
          hub,
          "accounts.verified_groups.changed",
          now,
          now,
          %{}
        )
      end

      result
    end)
  end

  def invalidate_login_in_txn(txn, account_id) do
    Txn.q(txn, "DELETE FROM verified_login_evidence WHERE accountId=?1", [account_id])

    Txn.q(
      txn,
      """
      UPDATE account_membership_attestations SET withdrawnAt=?2
      WHERE withdrawnAt IS NULL AND id IN (
        SELECT attestationId FROM account_membership_members WHERE accountId=?1
      )
      """,
      [account_id, System.system_time(:millisecond)]
    )

    :ok
  end

  # Only a fresh observation from the established successful sign-in path may
  # mint provenance. A legacy retained identityKey is deliberately insufficient.
  def signed_in_in_txn(txn, id, %{"providerIdentityObserved" => true}) do
    [[provider, key, login]] =
      Txn.q(txn, "SELECT provider, identityKey, signedInAt FROM provider_accounts WHERE id=?1", [
        id
      ])

    Txn.q(
      txn,
      """
      INSERT INTO verified_provider_identities (provider, identityKey, groupId)
      VALUES (?1, ?2, ?3) ON CONFLICT(provider, identityKey) DO NOTHING
      """,
      [provider, key, "group_" <> Id.uuid4()]
    )

    [[group]] =
      Txn.q(
        txn,
        "SELECT groupId FROM verified_provider_identities WHERE provider=?1 AND identityKey=?2",
        [provider, key]
      )

    Txn.q(
      txn,
      """
      INSERT INTO verified_login_evidence VALUES (?1, ?2, ?3)
      ON CONFLICT(accountId) DO UPDATE SET signedInAt=excluded.signedInAt, groupId=excluded.groupId
      """,
      [id, login, group]
    )

    :ok
  end

  def signed_in_in_txn(_txn, _id, _identity), do: :ok

  def snapshot(db) do
    {:ok, result} = DB.transaction(db, fn txn -> project(txn) end)
    result
  end

  def confirm(db, actor, confirmation, members) when is_list(members) do
    valid =
      (confirmation == "standalone" and length(members) == 1) or
        (confirmation == "same_account" and length(members) > 1)

    if valid and Enum.all?(members, &valid_member?/1) and
         length(Enum.uniq_by(members, & &1["registrationId"])) == length(members) do
      transaction(db, fn txn -> confirm_in_txn(txn, actor, confirmation, members) end)
    else
      {:error, :invalid_confirmation}
    end
  end

  def confirm(_db, _actor, _confirmation, _members), do: {:error, :invalid_confirmation}

  def withdraw(db, id) when is_binary(id) do
    transaction(db, fn txn ->
      Txn.q(
        txn,
        "UPDATE account_membership_attestations SET withdrawnAt=?2 WHERE id=?1 AND withdrawnAt IS NULL",
        [id, System.system_time(:millisecond)]
      )

      if Txn.changes(txn) == 1,
        do: %{"withdrawn" => true},
        else: {:error, :attestation_not_active}
    end)
  end

  def withdraw(_db, _id), do: {:error, :invalid_confirmation}

  defp valid_member?(%{"registrationId" => id, "signedInAt" => login}),
    do: is_binary(id) and (is_integer(login) or is_nil(login))

  defp valid_member?(_), do: false

  defp confirm_in_txn(txn, actor, confirmation, members) do
    current = accounts(txn)

    if Enum.all?(members, fn m ->
         Enum.any?(current, fn [id, _, login, state, _] ->
           id == m["registrationId"] and login == m["signedInAt"] and state == "signed_in"
         end)
       end) do
      Txn.exec(txn, "SAVEPOINT membership_confirmation")
      now = System.system_time(:millisecond)
      id = "verification_" <> Id.uuid4()
      # A correction supersedes the entire old assertion, including standalone
      # assertions, rather than leaving a remnant with a different meaning.
      Enum.each(members, fn m ->
        Txn.q(
          txn,
          """
          UPDATE account_membership_attestations SET withdrawnAt=?2 WHERE id IN (
            SELECT attestationId FROM account_membership_members WHERE accountId=?1
          ) AND withdrawnAt IS NULL
          """,
          [m["registrationId"], now]
        )
      end)

      Txn.q(txn, "INSERT INTO account_membership_attestations VALUES (?1, ?2, ?3, ?4, NULL)", [
        id,
        actor,
        now,
        confirmation
      ])

      Enum.each(members, fn m ->
        Txn.q(txn, "INSERT INTO account_membership_members VALUES (?1, ?2, ?3)", [
          id,
          m["registrationId"],
          m["signedInAt"]
        ])
      end)

      {_groups, conflicts} = membership(txn)

      result =
        if not Enum.any?(conflicts, fn ids ->
             Enum.any?(members, &(&1["registrationId"] in ids))
           end) do
          %{"attestationId" => id}
        else
          Txn.exec(txn, "ROLLBACK TO membership_confirmation")
          {:error, :conflicting_membership}
        end

      Txn.exec(txn, "RELEASE membership_confirmation")
      result
    else
      {:error, :login_changed_or_unavailable}
    end
  end

  defp accounts(txn) do
    Txn.q(txn, """
    SELECT a.id, a.provider, a.signedInAt, a.loginState, e.groupId
    FROM provider_accounts a LEFT JOIN verified_login_evidence e
      ON e.accountId=a.id AND e.signedInAt=a.signedInAt
    WHERE a.loginState!='removed' AND a.kind='subscription' ORDER BY a.id
    """)
  end

  defp assertions(txn, rows) do
    current = Map.new(rows, fn [id, _, login, state, _] -> {id, {login, state}} end)

    Txn.q(txn, """
    SELECT v.id, m.accountId, m.signedInAt, v.confirmation FROM account_membership_attestations v
    JOIN account_membership_members m ON m.attestationId=v.id
    WHERE v.withdrawnAt IS NULL ORDER BY v.id, m.accountId
    """)
    |> Enum.group_by(&hd/1)
    |> Enum.filter(fn {_, members} ->
      Enum.all?(members, fn [_, id, login, _] -> match?({^login, _}, current[id]) end)
    end)
    |> Enum.map(fn {id, members} ->
      {id, Enum.map(members, &Enum.at(&1, 1)), Enum.at(hd(members), 3)}
    end)
  end

  # Compute connected components, then reject every operator edge in a
  # conflicting component. This also handles a later provider observation that
  # contradicts a previously valid operator confirmation.
  defp membership(txn) do
    rows = accounts(txn)
    assertions = assertions(txn, rows)

    provider_sets =
      rows
      |> Enum.reject(fn [_, _, _, _, g] -> is_nil(g) end)
      |> Enum.group_by(fn [_, _, _, _, g] -> g end, fn [id | _] -> id end)

    edges = Map.values(provider_sets) ++ Enum.map(assertions, &elem(&1, 1))
    components = components(Enum.map(rows, &hd/1), edges)

    conflicting =
      Enum.filter(components, fn ids ->
        selected = Enum.filter(rows, &(hd(&1) in ids))
        providers = Enum.uniq(Enum.map(selected, &Enum.at(&1, 1)))

        identities =
          selected |> Enum.map(&Enum.at(&1, 4)) |> Enum.reject(&is_nil/1) |> Enum.uniq()

        standalone_conflict =
          length(ids) > 1 and
            Enum.any?(assertions, fn
              {_, [member], "standalone"} -> member in ids
              _ -> false
            end)

        length(providers) > 1 or length(identities) > 1 or standalone_conflict
      end)

    bad = List.flatten(conflicting)
    good_assertions = Enum.reject(assertions, fn {_, ids, _} -> Enum.any?(ids, &(&1 in bad)) end)

    groups =
      components(
        Enum.map(rows, &hd/1),
        Map.values(provider_sets) ++ Enum.map(good_assertions, &elem(&1, 1))
      )
      |> Enum.flat_map(fn ids ->
        provider = Enum.find_value(rows, fn [id, _, _, _, g] -> if id in ids, do: g end)

        operator =
          Enum.find_value(good_assertions, fn {id, members, _} ->
            if hd(members) in ids, do: id
          end)

        if provider || operator do
          [
            %{
              "id" => provider || "group_" <> operator,
              "registrationIds" => Enum.sort(ids),
              "evidence" =>
                if(provider, do: ["provider_verified"], else: []) ++
                  if(operator, do: ["operator_verified"], else: [])
            }
          ]
        else
          []
        end
      end)

    {Enum.sort_by(groups, & &1["id"]), conflicting}
  end

  defp components(ids, edges) do
    Enum.reduce(edges, Enum.map(ids, &[&1]), fn edge, sets ->
      {joined, rest} = Enum.split_with(sets, &Enum.any?(&1, fn id -> id in edge end))
      [Enum.uniq(List.flatten(joined)) | rest]
    end)
  end

  defp project(txn) do
    {groups, _} = membership(txn)
    verified = Enum.flat_map(groups, & &1["registrationIds"])
    unresolved = accounts(txn) |> Enum.map(&hd/1) |> Enum.reject(&(&1 in verified))

    %{
      "groups" => groups,
      "allowanceRevisions" => Tightbeam.AllowanceBindings.revisions(txn, verified),
      "unverifiedRegistrationIds" => unresolved,
      "membershipComplete" => unresolved == []
    }
  end
end
