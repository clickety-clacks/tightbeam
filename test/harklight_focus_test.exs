defmodule Tightbeam.HarklightFocusTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{DB, Gateway, HarklightFocus, Model, Org, Placement, Wakes}

  @focus_a ~s({"clients":[{"connected":true,"device_id":"device-a","device_name":"Phone","in_front":true,"item_id":"i1","reported_at_ms":1,"screen":"chat","visible_entry_id":"e1"}]})
  @focus_b ~s({"clients":[{"connected":true,"device_id":"device-a","device_name":"Phone","in_front":true,"item_id":"i2","reported_at_ms":2,"screen":"chat","visible_entry_id":"e7"}]})
  @follow_a ~s({"data":{"focus":#{@focus_a}},"kind":"focus"})
  @follow_b ~s({"data":{"focus":#{@focus_b}},"kind":"focus"})
  @wait_ms 30_000

  setup tags do
    flag = :harklight_focus_optin
    previous = Application.fetch_env(:tightbeam, flag)
    Application.put_env(:tightbeam, flag, not Map.get(tags, :focus_off, false))

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:tightbeam, flag, value)
        :error -> Application.delete_env(:tightbeam, flag)
      end
    end)

    db = :"harklight_focus_#{System.unique_integer([:positive])}"
    start_supervised!({DB, path: ":memory:", name: db})
    :ok = ensure_all_schemas(db)

    {:ok, _} =
      DB.query(
        db,
        "INSERT INTO users(userId,isAdmin,creationKind,createdAt) VALUES('owner',0,'admin_add',1)"
      )

    main =
      Org.create(db, %{
        session_key: Org.personal_session_key("owner"),
        display_name: "Main",
        kind: "main",
        owner_user_id: "owner",
        origin: "user:owner",
        archetype: "default",
        host: Placement.local_host_name(),
        harness: "codex",
        provider: "openai",
        model: Model.new("fable")
      })

    [subscriber, bystander] =
      for name <- ["subscriber", "bystander"] do
        Org.create(db, %{
          session_key: "agent:focus:#{name}",
          display_name: name,
          owner_user_id: "owner",
          origin: "user:owner",
          spawned_by: main.session_key,
          archetype: "default",
          host: Placement.local_host_name(),
          harness: "codex",
          provider: "openai",
          model: Model.new("fable")
        })
      end

    handlers = Gateway.handlers(%{db: db, base_dir: System.tmp_dir!()})

    %{db: db, subscriber: subscriber, bystander: bystander, handlers: handlers}
  end

  defp call(session_key, verb) do
    %{
      verb: verb,
      origin: "session:" <> session_key,
      principal: {:session, session_key},
      transport_session_key: session_key,
      session_key: session_key,
      params: %{}
    }
  end

  defp table?(db) do
    DB.query(
      db,
      "SELECT 1 FROM sqlite_schema WHERE name='harklight_focus_subscriptions'"
    ) == {:ok, [[1]]}
  end

  defp wakes(db, session_key) do
    {:ok, rows} =
      DB.query(db, "SELECT wakeId FROM wakes WHERE sessionKey=?1 ORDER BY createdAt,wakeId", [
        session_key
      ])

    Enum.map(rows, fn [id] -> Wakes.get(db, id) end)
  end

  defp focus_wakes(db, session_key),
    do: Enum.filter(wakes(db, session_key), &(&1.prompt =~ "Focus JSON: "))

  defp focus_json(prompt),
    do: prompt |> String.split("Focus JSON: ") |> List.last() |> JSON.decode!()

  defp expiry_wakes(db, session_key),
    do: Enum.filter(wakes(db, session_key), &(&1.prompt =~ "subscription ended"))

  defp eventually(fun, deadline \\ nil) do
    deadline = deadline || System.monotonic_time(:millisecond) + @wait_ms

    cond do
      fun.() -> true
      System.monotonic_time(:millisecond) > deadline -> false
      true -> Process.sleep(20) && eventually(fun, deadline)
    end
  end

  # A fake harklight-agent on PATH. `focus` prints @focus_a once; `focus
  # --follow` runs the given body.
  defp fake_agent!(follow_body) do
    directory =
      Path.join(System.tmp_dir!(), "harklight-focus-test-#{System.unique_integer([:positive])}")

    File.mkdir_p!(directory)
    executable = Path.join(directory, "harklight-agent")

    File.write!(executable, """
    #!/bin/sh
    if [ "$1" = focus ] && [ "$2" = --follow ]; then
    printf '%s\\n' "$$" >> "$0.follows"
    #{follow_body}
    exit 0
    fi
    if [ "$1" = focus ]; then printf '%s\\n' '#{@focus_a}'; exit 0; fi
    echo "unexpected: $*" >&2
    exit 2
    """)

    File.chmod!(executable, 0o755)
    previous_path = System.get_env("PATH")
    System.put_env("PATH", directory <> ":" <> (previous_path || ""))

    on_exit(fn ->
      if previous_path,
        do: System.put_env("PATH", previous_path),
        else: System.delete_env("PATH")

      File.rm_rf!(directory)
    end)

    executable
  end

  defp gate! do
    gate = Path.join(System.tmp_dir!(), "focus-gate-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm(gate) end)
    gate
  end

  defp follows(executable) do
    case File.read(executable <> ".follows") do
      {:ok, text} -> length(String.split(text, "\n", trim: true))
      _ -> 0
    end
  end

  @tag :focus_off
  test "with the flag off the commands refuse, no table or watcher exists", ctx do
    refute table?(ctx.db)
    refute HarklightFocus.child_spec_if_enabled(db: ctx.db)

    for verb <- ["harklight-focus", "harklight-focus-subscribe"] do
      assert %{code: "harklight_focus_disabled"} =
               ctx.handlers[verb].(call(ctx.subscriber.session_key, verb))
    end

    refute table?(ctx.db)
    assert wakes(ctx.db, ctx.subscriber.session_key) == []
  end

  test "with the flag on the subscription table and watcher exist", ctx do
    assert table?(ctx.db)

    assert {Tightbeam.HarklightFocus, [db: :example]} =
             HarklightFocus.child_spec_if_enabled(db: :example)
  end

  test "before the follower reports, harklight-focus reads the agent once and writes nothing",
       ctx do
    fake_agent!("exit 0")
    assert table?(ctx.db)

    assert %{focus: %{"clients" => [client]}, changed_at: nil} =
             ctx.handlers["harklight-focus"].(call(ctx.subscriber.session_key, "harklight-focus"))

    assert client["device_name"] == "Phone"
    assert client["visible_entry_id"] == "e1"
    assert {:ok, [[0]]} = DB.query(ctx.db, "SELECT count(*) FROM harklight_focus_subscriptions")
    assert {:ok, [[0]]} = DB.query(ctx.db, "SELECT count(*) FROM wakes")
  end

  test "the follower runs without subscribers; harklight-focus answers from memory with when it changed",
       ctx do
    gate = gate!()

    executable =
      fake_agent!("""
      printf '%s\\n' '#{@follow_a}' '#{@follow_a}'
      while [ ! -f '#{gate}' ]; do sleep 0.05; done
      printf '%s\\n' '#{@follow_a}' '#{@follow_b}'
      while :; do sleep 1; done
      """)

    {:ok, clock} = Agent.start_link(fn -> 1_000 end)
    now = fn -> Agent.get_and_update(clock, &{&1, &1 + 1_000}) end
    read = fn -> ctx.handlers["harklight-focus"].(call(ctx.bystander.session_key, "x")) end

    watcher = start_supervised!({HarklightFocus, db: ctx.db, now: now})
    assert eventually(fn -> :sys.get_state(watcher).last == JSON.decode!(@focus_a) end)
    assert follows(executable) == 1

    # The first value is a baseline: Tightbeam has not seen focus change.
    assert %{focus: focus, changed_at: nil} = read.()
    assert focus == JSON.decode!(@focus_a)

    File.write!(gate, "")
    assert eventually(fn -> :sys.get_state(watcher).last == JSON.decode!(@focus_b) end)
    # Only the real change took a time; the repeated value did not.
    assert %{focus: focus, changed_at: 1_000} = read.()
    assert focus == JSON.decode!(@focus_b)

    # Nothing was written for focus itself.
    assert {:ok, [[0]]} = DB.query(ctx.db, "SELECT count(*) FROM wakes")
    assert follows(executable) == 1
  end

  test "subscribing records the session and its expiry message; subscribing again replaces it",
       ctx do
    key = ctx.subscriber.session_key
    subscribe = ctx.handlers["harklight-focus-subscribe"]

    assert %{subscribed: true, expires_at: first_expiry} = subscribe.(call(key, "x"))
    now = System.system_time(:millisecond)
    assert_in_delta first_expiry, now + 30 * 60_000, 5_000

    assert {:ok, [[^key, subscribed_at, ^first_expiry, first_wake]]} =
             DB.query(ctx.db, "SELECT * FROM harklight_focus_subscriptions")

    assert first_expiry - subscribed_at == 30 * 60_000

    assert [
             %{
               wake_id: ^first_wake,
               state: "pending",
               due_at: ^first_expiry,
               class: "fyi",
               origin: "process:tightbeam",
               prompt: prompt
             }
           ] = expiry_wakes(ctx.db, key)

    assert prompt =~ "ended after 30 minutes"
    assert prompt =~ "run `tightbeam harklight-focus-subscribe` again"

    Process.sleep(5)
    assert %{subscribed: true, expires_at: second_expiry} = subscribe.(call(key, "x"))
    assert second_expiry > first_expiry

    assert {:ok, [[^key, _, ^second_expiry, second_wake]]} =
             DB.query(ctx.db, "SELECT * FROM harklight_focus_subscriptions")

    assert second_wake != first_wake
    assert %{state: "canceled"} = Wakes.get(ctx.db, first_wake)
    assert %{state: "pending", due_at: ^second_expiry} = Wakes.get(ctx.db, second_wake)

    assert [^second_wake] =
             for(%{state: "pending", wake_id: id} <- expiry_wakes(ctx.db, key), do: id)

    assert wakes(ctx.db, ctx.bystander.session_key) == []
  end

  test "a caller without a session cannot subscribe", ctx do
    call = %{
      verb: "harklight-focus-subscribe",
      origin: "user:owner",
      principal: {:user, "owner"},
      session_key: nil,
      params: %{}
    }

    assert %{code: "harklight_focus_session_required"} =
             ctx.handlers["harklight-focus-subscribe"].(call)

    assert {:ok, [[0]]} = DB.query(ctx.db, "SELECT count(*) FROM harklight_focus_subscriptions")
  end

  test "a focus change wakes subscribers only, once per change", ctx do
    gate = gate!()

    executable =
      fake_agent!("""
      printf '%s\\n' '#{@follow_a}'
      while [ ! -f '#{gate}' ]; do sleep 0.05; done
      printf '%s\\n' '#{@follow_a}' 'not json' '#{@follow_b}'
      while :; do sleep 1; done
      """)

    key = ctx.subscriber.session_key

    assert %{subscribed: true} =
             ctx.handlers["harklight-focus-subscribe"].(call(key, "harklight-focus-subscribe"))

    # Started after the subscription, as at boot. The value it starts with is
    # not a change, so it is not delivered.
    watcher = start_supervised!({HarklightFocus, db: ctx.db})
    assert eventually(fn -> :sys.get_state(watcher).last == JSON.decode!(@focus_a) end)
    assert focus_wakes(ctx.db, key) == []

    File.write!(gate, "")
    assert eventually(fn -> length(focus_wakes(ctx.db, key)) == 1 end)

    assert [%{class: "fyi", origin: "process:tightbeam", prompt: prompt}] =
             focus_wakes(ctx.db, key)

    assert prompt =~ "Phone: in front, screen chat, item i2, entry e7."
    assert focus_json(prompt) == JSON.decode!(@focus_b)

    # The repeated focus and the non-JSON line were not delivered.
    assert :sys.get_state(watcher).last == JSON.decode!(@focus_b)
    assert length(focus_wakes(ctx.db, key)) == 1
    assert wakes(ctx.db, ctx.bystander.session_key) == []
    assert follows(executable) == 1
  end

  test "an expired subscription gets no more focus; the follower keeps running", ctx do
    gate = gate!()

    executable =
      fake_agent!("""
      printf '%s\\n' '#{@follow_a}' '#{@follow_b}'
      while [ ! -f '#{gate}' ]; do sleep 0.05; done
      printf '%s\\n' '#{@follow_a}'
      while :; do sleep 1; done
      """)

    key = ctx.subscriber.session_key
    # Subscribed long enough ago that the 30 minutes end shortly.
    now = System.system_time(:millisecond) - 30 * 60_000 + 1_500

    assert %{subscribed: true, expires_at: expires_at} =
             HarklightFocus.subscribe(ctx.db, call(key, "harklight-focus-subscribe"), now: now)

    watcher = start_supervised!({HarklightFocus, db: ctx.db})
    assert eventually(fn -> length(focus_wakes(ctx.db, key)) == 1 end)

    assert eventually(fn -> System.system_time(:millisecond) > expires_at end)
    File.write!(gate, "")
    assert eventually(fn -> :sys.get_state(watcher).last == JSON.decode!(@focus_a) end)

    # The change after expiry was not delivered, and the follower still runs.
    assert length(focus_wakes(ctx.db, key)) == 1
    assert is_port(:sys.get_state(watcher).port)
    assert follows(executable) == 1

    assert [%{state: "pending", due_at: ^expires_at, prompt: prompt}] =
             expiry_wakes(ctx.db, key)

    assert prompt =~ "run `tightbeam harklight-focus-subscribe` again"
  end

  test "a follower that exits is restarted; a value it already reported is not delivered again",
       ctx do
    # The first run prints A; every later run prints B.
    executable =
      fake_agent!("""
      if [ "$(wc -l < "$0.follows")" -eq 1 ]; then
      printf '%s\\n' '#{@follow_a}'
      else
      printf '%s\\n' '#{@follow_b}'
      fi
      """)

    key = ctx.subscriber.session_key

    assert %{subscribed: true} =
             ctx.handlers["harklight-focus-subscribe"].(call(key, "harklight-focus-subscribe"))

    start_supervised!({HarklightFocus, db: ctx.db, restart_delays: [50]})

    assert eventually(fn -> follows(executable) >= 4 end)
    assert [%{prompt: prompt}] = focus_wakes(ctx.db, key)
    assert focus_json(prompt) == JSON.decode!(@focus_b)
  end

  test "while the follower is down, a read is checked against the agent", ctx do
    # The follower reports A then B and exits; a one-shot read prints A.
    fake_agent!("printf '%s\\n' '#{@follow_a}' '#{@follow_b}'")
    {:ok, clock} = Agent.start_link(fn -> 7_000 end)

    watcher =
      start_supervised!(
        {HarklightFocus,
         db: ctx.db, restart_delays: [60_000], now: fn -> Agent.get(clock, & &1) end}
      )

    assert eventually(fn ->
             state = :sys.get_state(watcher)
             state.port == nil and state.last == JSON.decode!(@focus_b)
           end)

    # The remembered B is out of date; the current value comes back.
    assert %{focus: focus, changed_at: nil} =
             ctx.handlers["harklight-focus"].(call(ctx.bystander.session_key, "x"))

    assert focus == JSON.decode!(@focus_a)

    # When the agent agrees with memory, the remembered change time is kept.
    :sys.replace_state(watcher, &%{&1 | last: JSON.decode!(@focus_a)})

    assert %{changed_at: 7_000} =
             ctx.handlers["harklight-focus"].(call(ctx.bystander.session_key, "x"))
  end
end
