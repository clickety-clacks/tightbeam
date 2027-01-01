defmodule Tightbeam.PeopleMessages do
  @moduledoc "Durable conversations with people and their independent delivery relay."

  alias Tightbeam.{DB, Escalation, Id, Org, Wakes, WakeTriggers, WorkItemSummary}
  alias Tightbeam.DB.Txn
  alias Tightbeam.PeopleReadiness

  @mutations ~w(send update reply withdraw)
  @relay_commands ~w(collect report event lookup wait)
  @availability_refusals ~w(no_recipients decider_unreachable)
  @event_kinds ~w(chat answer seen reminder_not_seen reminder_not_acted joined left unreachable closed)

  def enabled?, do: Tightbeam.FeatureFlags.read(:people_messaging_enabled) == true

  def ensure_schema(db) do
    {:ok, :ok} =
      DB.transaction(db, fn txn ->
        Txn.exec(txn, """
        CREATE TABLE IF NOT EXISTS people_conversations (
          id TEXT PRIMARY KEY,
          sender TEXT NOT NULL,
          holder TEXT,
          revision INTEGER NOT NULL,
          state TEXT NOT NULL,
          message TEXT NOT NULL,
          relay TEXT,
          server TEXT,
          remote TEXT,
          answered INTEGER NOT NULL DEFAULT 0,
          UNIQUE (relay, server, remote)
        );
        CREATE INDEX IF NOT EXISTS people_conversations_holder ON people_conversations(holder);
        CREATE TABLE IF NOT EXISTS people_operations (
          seq INTEGER PRIMARY KEY,
          id TEXT NOT NULL UNIQUE,
          conversation TEXT NOT NULL REFERENCES people_conversations(id),
          actor TEXT NOT NULL,
          retryKey TEXT,
          request TEXT NOT NULL,
          record TEXT NOT NULL,
          report TEXT,
          wakeId TEXT,
          UNIQUE (actor, retryKey)
        );
        CREATE INDEX IF NOT EXISTS people_operations_waiting ON people_operations(conversation, seq)
          WHERE report IS NULL;
        CREATE INDEX IF NOT EXISTS people_operations_wake ON people_operations(wakeId) WHERE wakeId IS NOT NULL;
        CREATE TABLE IF NOT EXISTS people_published_revisions (
          conversation TEXT NOT NULL REFERENCES people_conversations(id),
          remoteRevision INTEGER NOT NULL CHECK(remoteRevision > 0),
          revision INTEGER NOT NULL CHECK(revision > 0),
          operation TEXT NOT NULL UNIQUE REFERENCES people_operations(id),
          PRIMARY KEY (conversation, remoteRevision)
        );
        CREATE TABLE IF NOT EXISTS people_events (
          conversation TEXT NOT NULL REFERENCES people_conversations(id),
          kind TEXT NOT NULL,
          event TEXT NOT NULL,
          payload TEXT NOT NULL,
          wakeId TEXT,
          PRIMARY KEY (conversation, kind, event)
        );
        CREATE INDEX IF NOT EXISTS people_events_wake ON people_events(wakeId) WHERE wakeId IS NOT NULL;
        """)
      end)

    :ok
  end

  def dispatch(db, call, relay) do
    if enabled?() do
      dispatch_enabled(db, call, relay)
    else
      error("people_messaging_not_enabled", "people messaging is not enabled")
    end
  end

  defp dispatch_enabled(
         db,
         %{
           verb: "people-" <> command,
           principal: {:session, session},
           transport_session_key: session,
           params: params
         },
         relay
       )
       when is_map(params) do
    cond do
      command in @relay_commands and session != relay ->
        error("forbidden", "people-message relay permission required")

      command == "wait" ->
        wait_for_records(db, params)

      true ->
        {:ok, result} =
          transaction(db, command, params, fn txn ->
            case command do
              "collect" ->
                collect(txn, params)

              "report" ->
                report(txn, session, params)

              "lookup" ->
                lookup(txn, session, params)

              "event" ->
                receive_event(txn, session, params)

              "status" ->
                status(txn, session, params)

              mutation when mutation in @mutations ->
                mutate(txn, mutation, session, params, relay)
            end
          end)

        case result do
          {acknowledgment, fact_id} when is_integer(fact_id) ->
            Wakes.nudge_matching(Tightbeam.WakeScheduler, fact_id)
            acknowledgment

          {acknowledgment, nil} ->
            acknowledgment

          acknowledgment ->
            acknowledgment
        end
    end
  end

  defp dispatch_enabled(_db, _call, _relay),
    do: error("forbidden", "authenticated session required")

  # A new ruling can also commit a plan edge. Recognize that edge through
  # the durable follow-up after the original answer and plan have committed.
  defp transaction(db, "event", %{"kind" => "answer"}, write) do
    DB.transaction_then(
      db,
      write,
      fn txn, result ->
        Wakes.row_commit_in_txn(txn, [])
        result
      end,
      data_kind: "row-commit-effects"
    )
  end

  defp transaction(db, _, _, write), do: DB.transaction(db, write)

  defp refresh_choice(txn, %{"decision_request_id" => id, "work_item_id" => work})
       when is_binary(id) do
    WorkItemSummary.source_changed_in_txn(txn, {:decisions, work, [id]})
  end

  defp refresh_choice(_, _), do: :ok

  defp mutate(txn, kind, session, params, relay) do
    key = params["key"]
    request = %{"kind" => kind, "params" => params}

    case if(is_binary(key),
           do:
             Txn.q(
               txn,
               "SELECT request, record FROM people_operations WHERE actor=?1 AND retryKey=?2",
               [session, key]
             ),
           else: []
         ) do
      [[saved, record]] ->
        if JSON.decode!(saved) == request,
          do: %{"record" => JSON.decode!(record), "relay_configured" => present?(relay)},
          else: error("conflict", "retry key already used")

      [] ->
        with :ok <- check(is_nil(key) or present?(key), "key must be nonblank"),
             {:ok, message} <- prepare(txn, kind, session, params) do
          %{
            "record" => append(txn, kind, session, key, request, message),
            "relay_configured" => present?(relay)
          }
        end
    end
  end

  defp prepare(txn, "send", sender, params) do
    work = params["work_item_id"]
    rule = params["answer_rule"]
    choices = params["choices"] || []
    decision = params["decision_request_id"]

    with :ok <- check(present?(work), "work_item_id required"),
         [[owner]] <- Txn.q(txn, "SELECT ownerUserId FROM work_items WHERE id=?1", [work]),
         addresses <- default_addresses(params["addresses"], owner),
         :ok <-
           check(
             is_list(addresses) and addresses != [] and Enum.all?(addresses, &present?/1) and
               Enum.uniq(addresses) == addresses,
             "addresses must be distinct nonblank strings"
           ),
         :ok <- validate_content(params["title"], params["body"], choices),
         :ok <-
           check(
             is_nil(params["organization"]) or present?(params["organization"]),
             "organization must be nonblank"
           ),
         :ok <- validate_rule(txn, sender, work, decision, rule, choices) do
      id = Id.uuid4()

      message = %{
        "conversation_id" => id,
        "sender_session" => sender,
        "addresses" => addresses,
        "title" => params["title"],
        "body" => params["body"],
        "choices" => choices,
        "answer_rule" => rule,
        "revision" => 1,
        "work_item_id" => work,
        "address" => nil,
        "organization" => params["organization"],
        "decision_request_id" => decision
      }

      Txn.q(
        txn,
        """
        INSERT INTO people_conversations(id,sender,holder,revision,state,message)
        VALUES(?1,?2,?2,1,'open',?3)
        """,
        [id, sender, JSON.encode!(message)]
      )

      {:ok, message}
    else
      [] -> error("not_found", "work item not found")
      failure -> failure
    end
  end

  defp prepare(txn, kind, session, params) do
    with {:ok, conversation} <- conversation(txn, params["conversation_id"]),
         :ok <- check(conversation.state == "open", "conversation is closed"),
         :ok <-
           check(
             session == if(kind == "reply", do: conversation.holder, else: conversation.sender),
             "conversation authority required"
           ) do
      change(txn, kind, conversation, params)
    end
  end

  defp change(txn, "update", %{message: message} = conversation, params) do
    choices = Map.get(params, "choices", message["choices"])

    with :ok <- check(params["revision"] == message["revision"], "current revision required"),
         :ok <- validate_content(params["title"], params["body"], choices),
         :ok <-
           validate_rule(
             txn,
             conversation.sender,
             message["work_item_id"],
             message["decision_request_id"],
             message["answer_rule"],
             choices
           ) do
      updated =
        Map.merge(message, %{
          "title" => params["title"],
          "body" => params["body"],
          "choices" => choices,
          "revision" => message["revision"] + 1
        })

      Txn.q(txn, "UPDATE people_conversations SET revision=?2, message=?3 WHERE id=?1", [
        conversation.id,
        updated["revision"],
        JSON.encode!(updated)
      ])

      {:ok, updated}
    end
  end

  defp change(_txn, "reply", %{message: message}, params) do
    with :ok <- check(present?(params["body"]), "reply body required"),
         :ok <-
           check(
             is_nil(params["address"]) or present?(params["address"]),
             "mention must be nonblank"
           ) do
      {:ok, Map.merge(message, Map.take(params, ["body", "address"]))}
    end
  end

  defp change(txn, "withdraw", conversation, _params) do
    Txn.q(txn, "UPDATE people_conversations SET state='withdrawn' WHERE id=?1", [conversation.id])
    {:ok, conversation.message}
  end

  defp default_addresses(addresses, owner) when addresses in [nil, []], do: ["user:" <> owner]
  defp default_addresses(addresses, _owner), do: addresses

  defp validate_content(title, body, choices) do
    with :ok <- check(present?(title) and present?(body), "title and body required"),
         :ok <-
           check(
             is_list(choices) and
               Enum.all?(choices, fn
                 %{"id" => id, "label" => label} -> present?(id) and present?(label)
                 _ -> false
               end),
             "choices need an id and label"
           ) do
      ids = Enum.map(choices, & &1["id"])
      check(Enum.uniq(ids) == ids, "choice ids must be distinct")
    end
  end

  defp validate_rule(_txn, _sender, _work, nil, nil, []), do: :ok
  defp validate_rule(_txn, _sender, _work, nil, %{"kind" => "first"}, _choices), do: :ok

  defp validate_rule(
         txn,
         sender,
         work,
         decision,
         %{"kind" => "named", "address" => address},
         choices
       )
       when is_binary(decision) do
    Escalation.validate_people_decision_in_txn(txn, decision, sender, work, address, choices)
  end

  defp validate_rule(_txn, _sender, _work, _decision, _rule, _choices),
    do: error("invalid", "invalid answer rule")

  defp append(txn, kind, actor, key, request, message) do
    id = if kind == "send", do: message["conversation_id"], else: Id.uuid4()

    record =
      Map.merge(message, %{"id" => id, "kind" => kind, "delivery_state" => "waiting_undelivered"})

    Txn.q(
      txn,
      """
      INSERT INTO people_operations(id,conversation,actor,retryKey,request,record)
      VALUES(?1,?2,?3,?4,?5,?6)
      """,
      [id, message["conversation_id"], actor, key, JSON.encode!(request), JSON.encode!(record)]
    )

    if kind == "withdraw", do: refresh_choice(txn, message)
    PeopleReadiness.changed_in_txn(txn)
    record
  end

  defp wait_for_records(db, params) do
    timeout = Map.get(params, "timeout_ms", 15_000)

    with :ok <-
           check(
             is_integer(timeout) and timeout in 0..20_000,
             "timeout_ms must be between 0 and 20000"
           ) do
      PeopleReadiness.wait(timeout, fn -> DB.read_transaction!(db, &collect(&1, params)) end)
    end
  end

  defp collect(txn, params) do
    limit = Map.get(params, "limit", 50)

    if is_integer(limit) and limit in 1..100 do
      records =
        Txn.q(
          txn,
          """
          SELECT o.record,c.server,c.remote
          FROM people_operations o JOIN people_conversations c ON c.id=o.conversation
          WHERE o.report IS NULL
            AND NOT EXISTS (
              SELECT 1 FROM people_operations before
              WHERE before.conversation=o.conversation AND before.report IS NULL AND before.seq<o.seq
            )
          ORDER BY o.seq LIMIT ?1
          """,
          [limit]
        )

      %{
        records:
          Enum.map(records, fn
            [record, nil, nil] ->
              JSON.decode!(record)

            [record, server, remote] ->
              Map.merge(JSON.decode!(record), %{
                "server_id" => server,
                "remote_conversation_id" => remote
              })
          end)
      }
    else
      error("invalid", "limit must be between 1 and 100")
    end
  end

  defp status(txn, session, params) do
    with {:ok, conversation} <- conversation(txn, params["conversation_id"]),
         :ok <-
           check(
             session in [conversation.sender, conversation.holder],
             "conversation authority required"
           ) do
      operations =
        Txn.q(
          txn,
          "SELECT record, report FROM people_operations WHERE conversation=?1 ORDER BY seq",
          [conversation.id]
        )
        |> Enum.map(fn [record, report] ->
          if report do
            Map.merge(JSON.decode!(record), %{
              "delivery_state" => "reported",
              "report" => JSON.decode!(report)
            })
          else
            JSON.decode!(record)
          end
        end)

      %{
        "conversation_id" => conversation.id,
        "state" => conversation.state,
        "operations" => operations
      }
    end
  end

  defp report(txn, relay, params) do
    id = params["id"]

    case if(is_binary(id),
           do:
             Txn.q(
               txn,
               "SELECT seq, conversation, record, report FROM people_operations WHERE id=?1",
               [id]
             ),
           else: []
         ) do
      [[_, _, _, saved]] when is_binary(saved) ->
        if JSON.decode!(saved) == params,
          do: %{accepted: true, duplicate: true},
          else: error("conflict", "operation already reported")

      [[seq, conversation_id, record, nil]] ->
        with {:ok, conversation} <- conversation(txn, conversation_id),
             [] <-
               Txn.q(
                 txn,
                 "SELECT 1 FROM people_operations WHERE conversation=?1 AND seq<?2 AND report IS NULL LIMIT 1",
                 [conversation_id, seq]
               ),
             record = JSON.decode!(record),
             :ok <- validate_report(record, params),
             :ok <- validate_publication(txn, record, params),
             :ok <- bind_remote(txn, relay, conversation, record, params) do
          record_publication(txn, record, params["remote_revision"])
          wake = notify(txn, conversation, "People message delivery", params)

          Txn.q(txn, "UPDATE people_operations SET report=?2, wakeId=?3 WHERE id=?1", [
            id,
            JSON.encode!(params),
            wake
          ])

          if record["kind"] == "update" and is_integer(params["remote_revision"]),
            do: refresh_choice(txn, record)

          PeopleReadiness.changed_in_txn(txn)
          %{accepted: true, duplicate: false}
        else
          [_ | _] -> error("conflict", "earlier operation awaits its report")
          failure -> failure
        end

      [] ->
        error("not_found", "operation not found")
    end
  end

  defp validate_report(record, %{"outcomes" => outcomes} = params) when is_list(outcomes) do
    addresses = record["addresses"]

    valid =
      Enum.all?(outcomes, fn
        %{"address" => address, "status" => state} ->
          address in addresses and state in ~w(reached not_reachable refused)

        _ ->
          false
      end)

    with :ok <-
           check(
             valid and Enum.uniq_by(outcomes, & &1["address"]) == outcomes,
             "invalid address outcomes"
           ) do
      case params["refusal"] do
        nil ->
          :ok

        %{"code" => code, "message" => message} ->
          availability_failure = record["kind"] == "send" and code in @availability_refusals
          no_delivery = Enum.all?(outcomes, &(&1["status"] != "reached"))

          check(
            present?(code) and present?(message) and
              (outcomes == [] or (availability_failure and no_delivery)),
            "invalid whole-operation refusal"
          )

        _ ->
          error("invalid", "invalid whole-operation refusal")
      end
    end
  end

  defp validate_report(_record, _params), do: error("invalid", "outcomes array required")

  defp bind_remote(txn, relay, conversation, %{"kind" => "send"}, params) do
    server = params["server_id"]
    remote = params["remote_conversation_id"]
    reached = Enum.any?(params["outcomes"], &(&1["status"] == "reached"))

    cond do
      present?(server) and present?(remote) and is_nil(params["refusal"]) ->
        case Txn.q(
               txn,
               "SELECT id FROM people_conversations WHERE relay=?1 AND server=?2 AND remote=?3",
               [relay, server, remote]
             ) do
          [] ->
            Txn.q(
              txn,
              "UPDATE people_conversations SET relay=?2,server=?3,remote=?4 WHERE id=?1",
              [conversation.id, relay, server, remote]
            )

            :ok

          _ ->
            error("conflict", "remote conversation already bound")
        end

      is_nil(server) and is_nil(remote) and not reached ->
        Txn.q(txn, "UPDATE people_conversations SET state='undelivered' WHERE id=?1", [
          conversation.id
        ])

        rows =
          Txn.q(
            txn,
            """
            SELECT id FROM people_operations
            WHERE conversation=?1 AND id<>?1 AND report IS NULL ORDER BY seq
            """,
            [conversation.id]
          )

        Enum.each(rows, fn [id] ->
          report = %{
            "id" => id,
            "outcomes" => [],
            "refusal" => %{
              "code" => "initial_send_undelivered",
              "message" => "The initial send established no conversation"
            }
          }

          Txn.q(txn, "UPDATE people_operations SET report=?2 WHERE id=?1", [
            id,
            JSON.encode!(report)
          ])
        end)

        :ok

      true ->
        error("invalid", "successful send needs both remote identifiers")
    end
  end

  defp bind_remote(_txn, _relay, _conversation, _record, _params), do: :ok

  defp validate_publication(txn, record, params) do
    remote = params["remote_revision"]

    publishes =
      is_nil(params["refusal"]) and
        (record["kind"] == "update" or
           (record["kind"] == "send" and present?(params["remote_conversation_id"])))

    if publishes do
      [[current]] =
        Txn.q(
          txn,
          """
          SELECT COALESCE(MAX(remoteRevision),0) FROM people_published_revisions WHERE conversation=?1
          """,
          [record["conversation_id"]]
        )

      check(
        is_integer(remote) and remote > current,
        "remote_revision must advance the delivered revision"
      )
    else
      check(is_nil(remote), "remote_revision is only accepted for successful sends and updates")
    end
  end

  defp record_publication(_txn, _record, nil), do: :ok

  defp record_publication(txn, record, remote) do
    Txn.q(
      txn,
      """
      INSERT INTO people_published_revisions(conversation,remoteRevision,revision,operation)
      VALUES(?1,?2,?3,?4)
      """,
      [record["conversation_id"], remote, record["revision"], record["id"]]
    )
  end

  defp lookup(txn, relay, params) do
    with {:ok, id} <- remote_conversation(txn, relay, params) do
      revisions =
        Txn.q(
          txn,
          """
          SELECT remoteRevision,revision FROM people_published_revisions
          WHERE conversation=?1 ORDER BY remoteRevision
          """,
          [id]
        )

      %{
        "conversation_id" => id,
        "revisions" =>
          Enum.map(revisions, fn [remote, revision] ->
            %{"remote_revision" => remote, "revision" => revision}
          end)
      }
    end
  end

  defp remote_conversation(txn, relay, params) do
    with :ok <-
           check(
             present?(params["server_id"]) and present?(params["remote_conversation_id"]),
             "remote conversation identifiers required"
           ),
         [[id]] <-
           Txn.q(
             txn,
             """
             SELECT id FROM people_conversations WHERE relay=?1 AND server=?2 AND remote=?3
             """,
             [relay, params["server_id"], params["remote_conversation_id"]]
           ) do
      {:ok, id}
    else
      [] -> error("not_found", "remote conversation not yet bound")
      failure -> failure
    end
  end

  defp published_revision(txn, id, remote) when is_integer(remote) and remote > 0 do
    case Txn.q(
           txn,
           """
           SELECT p.revision,o.record,
             p.remoteRevision=(SELECT MAX(latest.remoteRevision) FROM people_published_revisions latest WHERE latest.conversation=?1)
           FROM people_published_revisions p JOIN people_operations o ON o.id=p.operation
           WHERE p.conversation=?1 AND p.remoteRevision=?2
           """,
           [id, remote]
         ) do
      [[revision, record, current]] -> {:ok, revision, JSON.decode!(record), current == 1}
      [] -> error("revision_unbound", "remote revision has no accepted delivery report")
    end
  end

  defp published_revision(_txn, _id, _remote),
    do: error("invalid", "remote_revision must be a positive integer")

  defp receive_event(txn, relay, params) do
    kind = params["kind"]
    event = params["event_id"]

    with :ok <-
           check(
             kind in @event_kinds and present?(event),
             "invalid event identity"
           ),
         {:ok, id} <- remote_conversation(txn, relay, params),
         {:ok, conversation} <- conversation(txn, id) do
      case Txn.q(
             txn,
             "SELECT 1 FROM people_events WHERE conversation=?1 AND kind=?2 AND event=?3",
             [id, kind, event]
           ) do
        [[1]] -> %{accepted: true, duplicate: true}
        [] -> accept_new_event(txn, conversation, kind, event, params)
      end
    end
  end

  defp accept_new_event(txn, conversation, kind, event, params) do
    speaker = params["speaker"]
    content = params["content"]

    with {:ok, revision, message, current?} <-
           published_revision(txn, conversation.id, params["remote_revision"]),
         :ok <-
           check(
             valid_speaker?(speaker, params["server_id"]) and (kind != "chat" or is_map(speaker)),
             "invalid speaker"
           ),
         :ok <-
           check(
             is_map(content) and (kind != "answer" or present?(content["answer"])) and
               (kind != "chat" or present?(content["body"])),
             "invalid event content"
           ) do
      {disposition, ruling_wake, ruling_fact} =
        answer_disposition(txn, conversation, message, current?, kind, params)

      payload = Map.merge(params, %{"revision" => revision, "answer_disposition" => disposition})
      wake = ruling_wake || notify_event(txn, conversation, payload)

      Txn.q(
        txn,
        """
        INSERT INTO people_events(conversation,kind,event,payload,wakeId) VALUES(?1,?2,?3,?4,?5)
        """,
        [conversation.id, kind, event, JSON.encode!(payload), wake]
      )

      if kind == "closed" do
        Txn.q(
          txn,
          "UPDATE people_conversations SET state='closed' WHERE id=?1 AND state='open'",
          [conversation.id]
        )
      end

      if disposition == "ruled" do
        request = Escalation.raw_by_id_in_txn(txn, message["decision_request_id"])
        Escalation.publish_wait_source_in_txn(txn, request)
      end

      if kind == "closed", do: refresh_choice(txn, message)
      {%{accepted: true, duplicate: false}, ruling_fact}
    end
  end

  defp answer_disposition(_txn, _conversation, _message, _current?, kind, _params)
       when kind != "answer",
       do: {nil, nil, nil}

  defp answer_disposition(txn, conversation, message, current?, "answer", params) do
    if conversation.state == "open" and not conversation.answered and current? do
      case message["answer_rule"] do
        %{"kind" => "first"} ->
          mark_answered(txn, conversation.id)
          {"settled", nil, nil}

        %{"kind" => "named", "address" => address} ->
          with %{"address" => ^address} <- params["speaker"],
               {:ok, wake, fact} <-
                 Escalation.rule_people_decision_in_txn(
                   txn,
                   message,
                   params["content"]["answer"],
                   conversation.holder
                 ) do
            mark_answered(txn, conversation.id)
            {"ruled", wake, fact}
          else
            _ -> {"advice", nil, nil}
          end

        _ ->
          {"advice", nil, nil}
      end
    else
      {"advice", nil, nil}
    end
  end

  defp mark_answered(txn, id),
    do: Txn.q(txn, "UPDATE people_conversations SET answered=1 WHERE id=?1", [id])

  defp valid_speaker?(nil, _server), do: true

  defp valid_speaker?(%{"address" => address, "display_name" => name}, _server),
    do: present?(address) and present?(name)

  defp valid_speaker?(
         %{"server_id" => server, "person_id" => person, "display_name" => name},
         server
       ),
       do: present?(person) and present?(name)

  defp valid_speaker?(_, _server), do: false

  @doc false
  def append_ruling_context_in_txn(txn, wake_id, prompt) do
    case Txn.q(
           txn,
           """
           SELECT e.payload,c.id,c.message FROM people_events e
           JOIN people_conversations c ON c.id=e.conversation
           WHERE e.wakeId=?1 AND e.kind='answer'
           """,
           [wake_id]
         ) do
      [[payload, id, message]] ->
        conversation = %{id: id, message: JSON.decode!(message)}
        prompt <> "\n\n" <> event_prompt(conversation, JSON.decode!(payload))

      [] ->
        prompt
    end
  end

  defp notify_event(txn, conversation, payload) do
    notify_prompt(txn, conversation.holder, event_prompt(conversation, payload))
  end

  defp event_prompt(conversation, payload) do
    name = get_in(payload, ["speaker", "display_name"]) || "Delivery service"
    message_prompt(conversation, "People message #{payload["kind"]} from #{name}", payload)
  end

  defp notify(txn, conversation, title, payload) do
    notify_prompt(txn, conversation.holder, message_prompt(conversation, title, payload))
  end

  defp message_prompt(conversation, title, payload) do
    notice =
      Map.merge(payload, %{
        "conversation_id" => conversation.id,
        "work_item_id" => conversation.message["work_item_id"]
      })

    title <> "\n\n" <> JSON.encode!(notice)
  end

  defp notify_prompt(_txn, nil, _prompt), do: nil

  defp notify_prompt(txn, session, prompt) do
    Wakes.schedule_in_txn(txn, %{
      session_key: session,
      origin: "process:tightbeam",
      class: "fyi",
      due_at: System.system_time(:millisecond),
      prompt: prompt
    }).wake_id
  end

  def retire_in_txn(txn, session) do
    if enabled?(), do: retire_enabled_in_txn(txn, session), else: :ok
  end

  defp retire_enabled_in_txn(txn, session) do
    rows = Txn.q(txn, "SELECT id FROM people_conversations WHERE holder=?1", [session])

    if rows != [] do
      successor = successor(txn, session, MapSet.new())

      messages =
        Enum.map(rows, fn [id] ->
          {:ok, conversation} = conversation(txn, id)
          move_pending_wakes(txn, id, session, successor)
          handoff_ruling_context(txn, conversation, successor)

          if successor do
            Txn.q(txn, "UPDATE people_conversations SET holder=?2 WHERE id=?1", [id, successor])
          else
            Txn.q(txn, "UPDATE people_conversations SET holder=NULL,state='closed' WHERE id=?1", [
              id
            ])

            if conversation.state == "open" do
              message =
                Map.put(
                  conversation.message,
                  "body",
                  "This conversation is closing because no agent inherited it."
                )

              append(txn, "close", session, nil, %{}, message)
            end
          end

          conversation.message
        end)

      unless successor do
        messages
        |> Enum.filter(&is_binary(&1["decision_request_id"]))
        |> Enum.group_by(& &1["work_item_id"], & &1["decision_request_id"])
        |> Enum.each(fn {work, ids} ->
          WorkItemSummary.source_changed_in_txn(txn, {:decisions, work, ids})
        end)
      end
    end

    :ok
  end

  defp successor(txn, session, visited) do
    if not MapSet.member?(visited, session) do
      role =
        Txn.q(
          txn,
          """
          SELECT r.boundSessionKey FROM retirement_blockers b
          JOIN unfinished_retirements u ON u.id=b.retirementId
          JOIN roles r ON r.name=b.reference
          WHERE b.kind='role' AND b.sessionKey=?1 AND r.createdAt<u.createdAt
            AND r.boundSessionKey IS NOT NULL AND r.boundSessionKey<>?1
          ORDER BY r.name
          """,
          [session]
        )

      handovers =
        Txn.q(
          txn,
          """
          SELECT newOwnerSessionKey FROM retirement_owner_transfers
          WHERE formerOwnerSessionKey=?1 ORDER BY id
          """,
          [session]
        )

      (List.flatten(role ++ handovers) ++
         Enum.map(
           Tightbeam.SessionStore.current_parent_rows_in_txn(txn, session),
           &hd/1
         ))
      |> Enum.reject(&is_nil/1)
      |> Enum.find_value(fn candidate ->
        case Org.get_in_txn(txn, candidate) do
          %{state: "active"} -> candidate
          %{state: "retired"} -> successor(txn, candidate, MapSet.put(visited, session))
          _ -> nil
        end
      end)
    end
  end

  defp move_pending_wakes(txn, id, retiring, successor) do
    condition_kind = WakeTriggers.field_sql("w", "t", "conditionKind")

    Txn.q(
      txn,
      """
      SELECT w.wakeId FROM wakes w
      LEFT JOIN wake_triggers t ON t.wakeId=w.wakeId
      WHERE w.state='pending' AND #{condition_kind} IS NULL AND w.wakeId IN (
        SELECT wakeId FROM people_events WHERE conversation=?1 UNION
        SELECT wakeId FROM people_operations WHERE conversation=?1
      )
      """,
      [id]
    )
    |> Enum.each(fn [wake_id] ->
      if successor do
        {:ok, _} = Wakes.readdress_pending_in_txn(txn, wake_id, successor)
      else
        true =
          Wakes.cancel_in_txn(txn, %{
            wake_id: wake_id,
            requester: %{kind: "process", id: "tightbeam:retirement"},
            reason_kind: "target_retired",
            causal_source: %{kind: "session_transition", id: retiring},
            outcome: %{kind: "no_replacement"}
          })
      end
    end)
  end

  defp handoff_ruling_context(txn, conversation, successor) do
    condition_kind = WakeTriggers.field_sql("w", "t", "conditionKind")

    pending =
      Txn.q(
        txn,
        """
        SELECT e.event,e.payload FROM people_events e
        JOIN wakes w ON w.wakeId=e.wakeId
        LEFT JOIN wake_triggers t ON t.wakeId=w.wakeId
        WHERE e.conversation=?1 AND e.kind='answer'
          AND #{condition_kind}='escalation-ruled' AND w.state='pending'
        """,
        [conversation.id]
      )

    Enum.each(pending, fn [event, payload] ->
      replacement = notify_event(txn, %{conversation | holder: successor}, JSON.decode!(payload))

      Txn.q(
        txn,
        "UPDATE people_events SET wakeId=?3 WHERE conversation=?1 AND kind='answer' AND event=?2",
        [conversation.id, event, replacement]
      )
    end)
  end

  defp conversation(txn, id) when is_binary(id) do
    case Txn.q(
           txn,
           "SELECT sender, holder, state, message, answered FROM people_conversations WHERE id=?1",
           [id]
         ) do
      [[sender, holder, state, message, answered]] ->
        {:ok,
         %{
           id: id,
           sender: sender,
           holder: holder,
           state: state,
           message: JSON.decode!(message),
           answered: answered == 1
         }}

      [] ->
        error("not_found", "conversation not found")
    end
  end

  defp conversation(_txn, _id), do: error("invalid", "conversation_id required")

  defp check(true, _message), do: :ok
  defp check(false, message), do: error("invalid", message)
  defp present?(value), do: is_binary(value) and String.trim(value) != ""
  defp error(code, message), do: %{code: code, message: message}
end
