defmodule Tightbeam.RowReactions.CapacityEvents do
  @moduledoc """
  Rail events about subscription capacity and recovery.

  * `capacity_remaining_changed`: a successful usage reading changed a
    window's remaining percent from the last value known for that window.
  * `harness_recovered`: one outage episode on a harness and host ended or had
    its admission fence lifted (a usage-limit reset, a recovery check, a
    successful turn, a met recovery condition, an expired hold, restored
    credentials or an operator repair). Once per episode. `stillHeld` says
    whether another outage still holds that harness and host.
  * `account_recovered`: one account's usage limit cleared, or its rejected
    sign-in works again. Once per episode.

  Each event is admitted in the transaction that commits its source change,
  and only when a loaded rail lists its kind. A quota event is kept only when
  a rail selects it, so ordinary polls store nothing. A rail that fails to
  evaluate is logged and rolled back without failing the source change.
  """

  alias Tightbeam.{ErrorDiagnostic, Org, Rules}
  alias Tightbeam.DB.Txn
  alias Tightbeam.RowReactions
  alias Tightbeam.RowReactions.{Cutover, Plan}
  require Logger

  @quota "capacity_remaining_changed"
  @harness "harness_recovered"
  @account "account_recovered"

  def kinds, do: [@quota, @harness, @account]

  # ---------------------------------------------------------------- quota

  @doc """
  Compare a committed capacity reading with the last known value of each of
  its windows. `account` is the provider account row the reading belongs to.
  """
  def quota_in_txn(txn, account, previous, next) do
    with %{sample: %{windows: windows} = sample} when is_list(windows) <- next,
         nil <- next.error,
         true <- sample != previous.sample,
         true <- listened?(txn, @quota) do
      context = account_context(txn, account)

      for window <- windows,
          after_used = used(window),
          is_number(after_used),
          known = last_known(previous, window[:id]),
          known != nil,
          before_used = used(known.window),
          before_used != after_used do
        event = quota_event(context, window, known, sample, next.completed_at)
        guarded(txn, @quota, fn -> if admit(txn, event) == [], do: :discard, else: :keep end)
      end
    end

    :ok
  end

  defp used(window), do: window[:used_percent]

  # The last successful value for this window: the previous sample, or the
  # newest retained history entry that carried the window. A failed reading
  # keeps the previous sample, so it neither fires nor hides a crossing.
  defp last_known(previous, id) do
    samples =
      [previous.sample | Enum.reverse(previous.history || [])]
      |> Enum.reject(&is_nil/1)

    Enum.find_value(samples, fn sample ->
      case Enum.find(sample[:windows] || [], &(&1[:id] == id and is_number(&1[:used_percent]))) do
        nil -> nil
        window -> %{window: window, observed_at: sample[:observed_at]}
      end
    end)
  end

  defp quota_event(context, window, known, sample, completed_at) do
    before_remaining = remaining(known.window)
    after_remaining = remaining(window)

    window_view = %{
      "id" => window[:id],
      "name" => window[:name],
      "windowSeconds" => window[:window_seconds],
      "scope" => window[:scope],
      "model" => window[:model],
      "resetsAt" => window[:resets_at]
    }

    summary =
      "#{account_phrase(context)}: #{window[:name] || window[:id]} remaining went from " <>
        "#{percent(before_remaining)} to #{percent(after_remaining)}" <>
        reset_phrase(window[:resets_at]) <> "."

    context
    |> base_event(@quota, completed_at)
    |> Map.merge(%{
      "id" => "capacity-remaining:#{context["accountId"]}:#{window[:id]}:#{sample[:observed_at]}",
      "source" => %{"kind" => "capacity_observation", "id" => context["accountId"]},
      "window" => window_view,
      "direction" => if(after_remaining < before_remaining, do: "down", else: "up"),
      "before" => %{
        "remainingPercent" => before_remaining,
        "usedPercent" => known.window[:used_percent],
        "resetsAt" => known.window[:resets_at],
        "observedAt" => known.observed_at
      },
      "after" => %{
        "remainingPercent" => after_remaining,
        "usedPercent" => window[:used_percent],
        "resetsAt" => window[:resets_at],
        "observedAt" => sample[:observed_at]
      },
      "summary" => summary
    })
  end

  defp remaining(window), do: normalize(100 - window[:used_percent])

  # ------------------------------------------------------------- recovery

  @doc """
  A harness-health incident resolved, expired, or had its shared admission
  fence lifted while it stayed open. The first of these fires once per
  incident, and for a usage-limit incident once per park of its route.
  """
  def harness_incident_recovered_in_txn(txn, incident_id, reason, at, lifted_fence \\ nil) do
    if listened?(txn, @harness) do
      with [[harness, host, failure_class, opened_at]] <-
             Txn.q(
               txn,
               "SELECT harness,host,failureClass,openedAt FROM harness_health_incidents WHERE id=?1",
               [incident_id]
             ),
           episode when is_binary(episode) <-
             incident_episode(txn, incident_id, failure_class, harness, host, lifted_fence) do
        hold_owner = Tightbeam.RowReactions.Snapshot.harness_health_hold(txn, incident_id)

        harness_event(txn, %{
          episode: episode,
          harness: harness,
          host: host,
          outage: failure_class,
          opened_at: opened_at,
          reason: reason,
          at: at,
          owner: hold_owner && hold_owner["ownerUserId"],
          provider: nil,
          source: %{"kind" => "harness_health_incident", "id" => incident_id},
          own_incident: incident_id
        })
      else
        _ -> :ok
      end
    end

    :ok
  end

  # A usage-limit incident stays open across its reset, and a limit hit after
  # the reset parks the route again under the same incident. Each park is
  # its own episode, named by the park fence's generation, which every new
  # park draws afresh. A lift reports the fence it deleted. A resolution
  # while the route is parked reports the standing fence; once no fence
  # stands, every earlier park of this incident was reported when it was
  # lifted, so a resolution then fires only if none was.
  defp incident_episode(
         _txn,
         incident_id,
         "rate-limit-dead",
         _harness,
         _host,
         {:fence, generation}
       ),
       do: "harness-health:#{incident_id}:#{generation}"

  defp incident_episode(txn, incident_id, "rate-limit-dead", harness, host, nil) do
    case Txn.q(txn, "SELECT generation FROM harness_park_fences WHERE adapterKey=?1", [
           "#{harness}:shared@#{host}"
         ]) do
      [[generation]] ->
        "harness-health:#{incident_id}:#{generation}"

      [] ->
        prefix = "harness-recovered:harness-health:#{incident_id}"

        if Txn.q(
             txn,
             "SELECT 1 FROM row_reaction_events WHERE eventId=?1 OR eventId LIKE ?2 LIMIT 1",
             [prefix, prefix <> ":%"]
           ) == [],
           do: "harness-health:" <> incident_id
    end
  end

  defp incident_episode(_txn, incident_id, _class, _harness, _host, _lifted),
    do: "harness-health:" <> incident_id

  @doc """
  A shared route's admission fence was deleted. Every rate-limit incident
  still open on that route has had its hold lifted.
  """
  def fence_lifted_in_txn(txn, adapter_key, generation, reason) do
    with [harness, host] <- String.split(adapter_key, ":shared@", parts: 2),
         true <- listened?(txn, @harness) do
      Txn.q(
        txn,
        """
        SELECT id FROM harness_health_incidents
        WHERE harness=?1 AND host=?2 AND state='open' AND failureClass='rate-limit-dead'
        """,
        [harness, host]
      )
      |> Enum.each(fn [id] ->
        harness_incident_recovered_in_txn(
          txn,
          id,
          reason,
          System.system_time(:millisecond),
          {:fence, generation}
        )
      end)
    end

    :ok
  end

  @doc "A terminal credential incident on a harness and host resolved."
  def credential_recovered_in_txn(txn, incident, at) do
    if listened?(txn, @harness) do
      harness_event(txn, %{
        episode: "credential:" <> incident.id,
        harness: incident.harness,
        host: incident.host,
        outage: "credential",
        opened_at: incident[:opened_at],
        reason: "credential_restored",
        at: at,
        owner: nil,
        provider: incident[:provider],
        source: %{"kind" => "terminal_credential_incident", "id" => incident.id},
        own_credential: incident.id
      })
    end

    :ok
  end

  defp harness_event(txn, episode) do
    account =
      case Txn.q(txn, "SELECT accountId FROM account_serving WHERE harness=?1 AND host=?2", [
             episode.harness,
             episode.host
           ]) do
        [[id]] when is_binary(id) -> account_row(txn, id)
        _ -> nil
      end

    context =
      account_context(
        txn,
        account ||
          %{
            "harness" => episode.harness,
            "host" => episode.host,
            "provider" => episode.provider || session_provider(txn, episode.harness, episode.host)
          },
        episode.owner
      )

    context =
      if episode.provider, do: Map.put(context, "provider", episode.provider), else: context

    still_held = still_held?(txn, episode)

    event =
      context
      |> base_event(@harness, episode.at)
      |> Map.merge(%{
        "id" => "harness-recovered:" <> episode.episode,
        "episodeId" => episode.episode,
        "source" => episode.source,
        "outage" => episode.outage,
        "reason" => episode.reason,
        "openedAt" => episode.opened_at,
        "stillHeld" => still_held,
        "summary" =>
          "The #{episode.harness} harness on #{episode.host} recovered " <>
            "(outage: #{episode.outage}; reason: #{episode.reason})" <>
            serving_phrase(context) <>
            if(still_held,
              do: ", but another outage still holds it on that host.",
              else: "."
            )
      })

    admit_once(txn, event)
  end

  # Whether another outage still holds the harness on that host, read after
  # the change that lifted this one: another open harness-health incident or
  # an open credential incident. A rate-limit incident counts only while its
  # fence stands; one lifted at its reset no longer holds anything. A park
  # fence on its own (a process closing, a launch settling) is not an outage.
  defp still_held?(txn, episode) do
    Txn.q(
      txn,
      """
      SELECT 1 FROM harness_health_incidents i
      WHERE i.harness=?1 AND i.host=?2 AND i.state='open' AND i.id IS NOT ?3
        AND (i.failureClass<>'rate-limit-dead' OR EXISTS (
          SELECT 1 FROM harness_park_fences f WHERE f.adapterKey=i.harness || ':shared@' || i.host))
      LIMIT 1
      """,
      [episode.harness, episode.host, Map.get(episode, :own_incident)]
    ) != [] or
      Txn.q(
        txn,
        """
        SELECT 1 FROM terminal_credential_incidents
        WHERE harness=?1 AND host=?2 AND state='open' AND id IS NOT ?3 LIMIT 1
        """,
        [episode.harness, episode.host, Map.get(episode, :own_credential)]
      ) != []
  end

  @doc "An account usage limit was cleared."
  def account_limit_cleared_in_txn(txn, limit_id) do
    if listened?(txn, @account) do
      case Txn.q(
             txn,
             """
             SELECT accountId,scope,observedAt,resetAt,clearedAt,clearCause
             FROM account_limits WHERE id=?1 AND clearedAt IS NOT NULL
             """,
             [limit_id]
           ) do
        [[_account, _scope, _observed, _reset, _cleared, "account_removed"]] ->
          :ok

        [[account_id, scope, observed_at, reset_at, cleared_at, cause]] ->
          account_event(txn, account_id, %{
            episode: "limit:" <> limit_id,
            problem: "usage_limit",
            limit_scope: scope,
            opened_at: observed_at,
            reset_at: reset_at,
            reason: cause,
            at: cleared_at
          })

        [] ->
          :ok
      end
    end

    :ok
  end

  @doc """
  The sign-in episode an account is recovering from, read before its row is
  updated to signed in, or nil. An account is recovering when it needs a new
  sign-in for a reason other than never having been verified, or when the
  provider rejected its current sign-in. A replacement sign-in first marks
  the row unverified, so the recorded rejection of the current sign-in
  identifies the episode then.
  """
  def login_recovery_episode_in_txn(txn, account_id) do
    case Txn.q(
           txn,
           """
           SELECT signedInAt,loginState,loginReason FROM provider_accounts
           WHERE id=?1 AND loginState IN ('needs_sign_in','unknown')
           """,
           [account_id]
         ) do
      # Never signed in through Tightbeam and never rejected: a first sign-in.
      [[nil, _state, "never_verified"]] ->
        nil

      [[signed_in_at, state, reason]] ->
        case rejected_sign_in(txn, account_id, signed_in_at) do
          [failure_id, failed_at] ->
            %{account_id: account_id, episode: "login:" <> failure_id, opened_at: failed_at}

          nil when state == "needs_sign_in" and reason != "never_verified" ->
            %{
              account_id: account_id,
              episode: "login:#{account_id}:#{signed_in_at || "initial"}:#{reason}",
              opened_at: nil
            }

          nil ->
            nil
        end

      [] ->
        nil
    end
  end

  # The newest recorded rejection, when it is of the current sign-in.
  defp rejected_sign_in(txn, account_id, signed_in_at) do
    case Txn.q(
           txn,
           """
           SELECT failureId,observedAt,signedInAt IS ?2 FROM account_login_failures
           WHERE accountId=?1 ORDER BY observedAt DESC, rowid DESC LIMIT 1
           """,
           [account_id, signed_in_at]
         ) do
      [[failure_id, failed_at, 1]] -> [failure_id, failed_at]
      _ -> nil
    end
  end

  def account_login_recovered_in_txn(_txn, nil, _reason, _at), do: :ok

  def account_login_recovered_in_txn(txn, episode, reason, at) do
    if listened?(txn, @account) do
      account_event(txn, episode.account_id, %{
        episode: episode.episode,
        problem: "sign_in",
        limit_scope: nil,
        opened_at: episode.opened_at,
        reset_at: nil,
        reason: reason,
        at: at
      })
    end

    :ok
  end

  defp account_event(txn, account_id, episode) do
    case account_row(txn, account_id) do
      nil ->
        :ok

      account ->
        context = account_context(txn, account)

        event =
          context
          |> base_event(@account, episode.at)
          |> Map.merge(%{
            "id" => "account-recovered:" <> episode.episode,
            "episodeId" => episode.episode,
            "source" => %{"kind" => "provider_account", "id" => account_id},
            "problem" => episode.problem,
            "limitScope" => episode.limit_scope,
            "reason" => episode.reason,
            "openedAt" => episode.opened_at,
            "resetAt" => episode.reset_at,
            "summary" =>
              "#{account_phrase(context)} recovered " <>
                "(problem: #{episode.problem}; reason: #{episode.reason})."
          })

        admit_once(txn, event)
    end
  end

  # -------------------------------------------------------------- context

  defp account_row(txn, id) do
    case Txn.q(
           txn,
           "SELECT id,label,provider,harness,host,kind FROM provider_accounts WHERE id=?1",
           [id]
         ) do
      [[id, label, provider, harness, host, kind]] ->
        %{
          "id" => id,
          "label" => label,
          "provider" => provider,
          "harness" => harness,
          "host" => host,
          "kind" => kind
        }

      [] ->
        nil
    end
  end

  defp session_provider(txn, harness, host) do
    case Txn.q(
           txn,
           """
           SELECT provider FROM sessions WHERE harness=?1
           ORDER BY host=?2 DESC, state='active' DESC, updatedAt DESC LIMIT 1
           """,
           [harness, host]
         ) do
      [[provider]] -> provider
      [] -> nil
    end
  end

  # Provider accounts have no owner of their own. The users with an active
  # session on the account's harness are the people its capacity serves,
  # as for account outage notices; the first by id is the owner, as for a
  # harness-health hold.
  defp account_context(txn, account, preferred_owner \\ nil) do
    owners =
      Txn.q(
        txn,
        "SELECT DISTINCT ownerUserId FROM sessions WHERE harness=?1 AND state='active' ORDER BY ownerUserId",
        [account["harness"]]
      )
      |> Enum.map(&hd/1)

    owner = preferred_owner || List.first(owners)

    %{
      "provider" => account["provider"],
      "harness" => account["harness"],
      "host" => account["host"],
      "accountId" => account["id"],
      "accountLabel" => account["label"],
      "accountKind" => account["kind"],
      "ownerUserId" => owner,
      "ownerUserIds" => Enum.uniq(Enum.reject([owner | owners], &is_nil/1)),
      "ownerMainSessionKey" => owner && Org.personal_session_key(owner)
    }
  end

  defp base_event(context, kind, at) do
    Map.merge(context, %{
      "org" => context["ownerUserId"] || "system",
      "kind" => kind,
      "at" => at,
      "principal" => %{"kind" => "process", "id" => "tightbeam"}
    })
  end

  defp account_phrase(%{"accountLabel" => label} = context) when is_binary(label),
    do: "Account #{label} (#{context["provider"]}, #{context["harness"]} on #{context["host"]})"

  defp account_phrase(context),
    do: "The #{context["harness"]} harness on #{context["host"]}"

  defp serving_phrase(%{"accountLabel" => label}) when is_binary(label),
    do: "; serving account #{label}"

  defp serving_phrase(_), do: ""

  defp reset_phrase(at) when is_integer(at),
    do:
      "; the window resets at " <>
        (at |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601())

  defp reset_phrase(_), do: ""

  defp percent(value) do
    text =
      if value == trunc(value),
        do: Integer.to_string(trunc(value)),
        else: :erlang.float_to_binary(value * 1.0, decimals: 1)

    text <> "%"
  end

  defp normalize(value) when is_float(value), do: Float.round(value, 4)
  defp normalize(value), do: value

  # ------------------------------------------------------------- admission

  defp listened?(txn, kind),
    do: Enum.any?(Rules.reaction_rails(txn), &Plan.matches_event?(&1, %{"kind" => kind}))

  defp admit(txn, event) do
    Cutover.adopt(txn)
    # Expressions and durable replay must see the same nested key types.
    RowReactions.admit(txn, event |> JSON.encode!() |> JSON.decode!())
  end

  # One event per episode: a later path through the same episode finds it,
  # whichever owner the earlier event was admitted under.
  defp admit_once(txn, event) do
    if Txn.q(txn, "SELECT 1 FROM row_reaction_events WHERE eventId=?1 LIMIT 1", [event["id"]]) !=
         [] do
      :ok
    else
      guarded(txn, event["kind"], fn ->
        admit(txn, event)
        :keep
      end)
    end
  end

  defp guarded(txn, kind, fun) do
    savepoint = "capacity_rail_event_#{System.unique_integer([:positive])}"
    checkpoint = Txn.handoff_checkpoint(txn)
    :ok = Txn.exec(txn, "SAVEPOINT #{savepoint}")

    try do
      case fun.() do
        :discard -> rollback(txn, savepoint, checkpoint)
        _ -> :ok = Txn.exec(txn, "RELEASE #{savepoint}")
      end
    rescue
      error ->
        rollback(txn, savepoint, checkpoint)

        Logger.warning(
          "#{kind} rail event was not admitted: " <> ErrorDiagnostic.safe_log_summary(error)
        )
    end

    :ok
  end

  defp rollback(txn, savepoint, checkpoint) do
    :ok = Txn.exec(txn, "ROLLBACK TO #{savepoint}")
    :ok = Txn.exec(txn, "RELEASE #{savepoint}")
    :ok = Txn.restore_handoffs(txn, checkpoint)
  end
end
