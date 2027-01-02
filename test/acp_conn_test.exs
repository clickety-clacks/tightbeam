defmodule Tightbeam.Acp.ConnTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.Acp.Conn

  test "a shutdown retains its class without the launch-exit reason payload" do
    conn =
      spawn(fn ->
        receive do
          {:"$gen_call", _from, :launch_exit} -> exit({:shutdown, "private-shutdown-marker"})
        end
      end)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert Conn.launch_exit(conn, 1_000) == nil
      end)

    assert log =~ "ACP launch-exit receipt unavailable (shutdown): process shut down"
    refute log =~ "private-shutdown-marker"
  end

  # Scripted fake adapter (node, same protocol as the TS fakes): responds to
  # initialize/echo/fail; "never" never answers; "slow" answers after a delay;
  # emits a notification on ping.me; issues a permission request on ask.back;
  # on session/cancel notification, ANSWERS the outstanding "never" request
  # (the quiescence signal).
  @fake ~S"""
  const rl = require("node:readline").createInterface({ input: process.stdin });
  const send = (o) => process.stdout.write(JSON.stringify({ jsonrpc: "2.0", ...o }) + "\n");
  let neverId = null;
  rl.on("line", (line) => {
    if (!line.trim()) return;
    const m = JSON.parse(line);
    if (m.method === "initialize") send({ id: m.id, result: { protocolVersion: 1 } });
    else if (m.method === "echo") send({ id: m.id, result: m.params });
    else if (m.method === "fail") send({ id: m.id, error: { code: -32000, message: "nope" } });
    else if (m.method === "never") { neverId = m.id; }
    else if (m.method === "slow") setTimeout(() => send({ id: m.id, result: { slow: true } }), 150);
    else if (m.method === "ping.me") send({ method: "session/update", params: { note: "hi" } });
    else if (m.method === "session/prompt" && m.params.permissionFixtures) {
      const requests = m.params.permissionFixtures;
      const answers = [];
      const next = (index) => {
        if (index === requests.length) {
          if (m.params.finishBeforePermission) return;
          return setTimeout(() => send({id: m.id, result: {answers}}), m.params.completionDelayMs || 0);
        }
        send({id: 900 + index, method: "session/request_permission", params: requests[index]});
        if (m.params.finishBeforePermission) send({id: m.id, result: {answers: []}});
        const onReply = (line) => {
          const response = JSON.parse(line);
          if (response.id !== 900 + index || !response.result?.outcome) return;
          rl.off("line", onReply);
          const outcome = response.result.outcome;
          const answer = outcome.optionId ?? outcome.outcome;
          answers.push(answer);
          if (m.params.reportPermissionFixture) {
            send({method: "fixture/permission", params: {answer}});
          }
          next(index + 1);
        };
        rl.on("line", onReply);
      };
      next(0);
    }
    else if (m.method === "ask.back") {
      send({ id: 900, method: "session/request_permission", params: { options: [
        { optionId: "reject", kind: "reject_once" }, { optionId: "allow-once", kind: "allow_once" } ] } });
      rl.once("line", (ans) => {
        const outcome = JSON.parse(ans).result.outcome;
        send({ id: m.id, result: { answered: outcome.optionId ?? outcome.outcome } });
      });
    }
    else if (m.method === "ask.unknown") {
      send({ id: 901, method: "fs/write_text_file", params: {} });
      rl.once("line", (ans) => send({ id: m.id, result: { code: JSON.parse(ans).error?.code } }));
    }
    else if (m.method === "session/cancel" && neverId !== null) {
      send({ id: neverId, error: { code: -32800, message: "canceled" } });
      neverId = null;
    }
  });
  """

  defp start_conn(ctx_name, opts \\ []) do
    script_path = Path.join(System.tmp_dir!(), "fake_adapter_#{ctx_name}.js")
    File.write!(script_path, @fake)

    start_supervised!(
      {Conn, [cmd: [System.find_executable("node"), script_path], subscriber: self()] ++ opts}
    )
  end

  test "request/response over ndjson; errors surface as tuples" do
    conn = start_conn("basic")
    assert {:ok, %{"protocolVersion" => 1}} = Conn.request(conn, "initialize", %{})
    assert {:ok, %{"a" => 1}} = Conn.request(conn, "echo", %{a: 1})
    assert {:error, %{"code" => -32000}} = Conn.request(conn, "fail", %{})
  end

  test "Antigravity approves only a single exact grant on its matching prompt" do
    conn = start_conn("antigravity_scoped_permissions", callback_policy: :antigravity)
    command = "/usr/bin/touch /scratch/marker"

    raw = %{
      "CommandLine" => command,
      "WaitMsBeforeAsync" => 5000,
      "toolSummary" => "scratch proof"
    }

    grant = %{kind: "execute", command_line: command, cwd: "/scratch"}
    tool = %{"toolCallId" => "scratch-tool", "kind" => "execute", "rawInput" => raw}

    options = [
      %{"optionId" => "always", "kind" => "allow_always"},
      %{"optionId" => "one", "kind" => "allow_once"}
    ]

    request = %{"sessionId" => "resident", "toolCall" => tool, "options" => options}
    write_raw = %{"Path" => "/scratch/write-marker", "Content" => "approved bytes"}
    write_grant = %{kind: "edit", raw_input: write_raw, cwd: "/scratch"}

    write_request =
      %{
        request
        | "toolCall" => %{"toolCallId" => "write-tool", "kind" => "edit", "rawInput" => write_raw}
      }

    fixtures = [
      %{request | "sessionId" => "different"},
      put_in(request, ["toolCall", "rawInput", "Cwd"], "/elsewhere"),
      put_in(request, ["toolCall", "rawInput", "BypassSandbox"], true),
      put_in(request, ["toolCall", "rawInput", "CommandLine"], command <> " different"),
      %{request | "options" => [hd(options)]},
      request,
      request,
      put_in(write_request, ["toolCall", "rawInput", "Content"], "unexpected bytes"),
      write_request
    ]

    params = %{sessionId: "resident", prompt: [], permissionFixtures: fixtures}

    expected = [
      "cancelled",
      "cancelled",
      "cancelled",
      "cancelled",
      "cancelled",
      "one",
      "cancelled",
      "cancelled",
      "one"
    ]

    assert {:ok, %{"answers" => ^expected}} =
             Conn.request(conn, "session/prompt", params,
               owner: self(),
               prompt_deadline: :infinity,
               permission_workspace: "/scratch",
               permission_grants: [grant, write_grant]
             )

    assert {:ok, %{"answers" => ["cancelled"]}} =
             Conn.request(conn, "session/prompt", %{params | permissionFixtures: [request]},
               owner: self(),
               prompt_deadline: :infinity,
               permission_grants: [grant]
             )

    incomplete = [%{}, %{"Path" => "/scratch/write-marker"}, %{"Content" => "approved bytes"}]

    for raw <- incomplete do
      bad_write = put_in(write_request, ["toolCall", "rawInput"], raw)

      assert {:ok, %{"answers" => ["cancelled"]}} =
               Conn.request(conn, "session/prompt", %{params | permissionFixtures: [bad_write]},
                 owner: self(),
                 prompt_deadline: :infinity,
                 permission_workspace: "/scratch",
                 permission_grants: [%{write_grant | raw_input: raw}]
               )
    end
  end

  @tag :tmp_dir
  test "managed Antigravity shares approval selection after the existing Rails gate",
       %{tmp_dir: root} do
    previous = :persistent_term.get(Tightbeam.Rails, [])
    on_exit(fn -> :persistent_term.put(Tightbeam.Rails, previous) end)
    rails = Path.join(root, "identity/rails")
    File.mkdir_p!(rails)

    File.write!(Path.join(rails, "fixture.toml"), """
    [[statute]]
    name = "blocked-fixture"
    on = "tool-call"
    mode = "gate"
    text = "Fixture denied by Rails."
    tool = "Bash"
    archetypes = ["*"]
    pattern = "blocked_marker"
    """)

    File.write!(Path.join(rails, "write.toml"), """
    [[statute]]
    name = "blocked-write"
    on = "tool-call"
    mode = "gate"
    text = "Fixture write denied by Rails."
    tool = "Write"
    archetypes = ["*"]
    pattern = "blocked_write"
    """)

    assert [_, _] = Tightbeam.Rails.load!(root)

    conn =
      start_conn("antigravity_managed_rails",
        callback_policy: :antigravity_managed,
        antigravity_rails: %{home: root, cli_bin: root}
      )

    options = [
      %{"optionId" => "reject", "kind" => "reject_once"},
      %{"optionId" => "allow-once", "kind" => "allow_once"}
    ]

    fixture = fn command ->
      %{
        "sessionId" => "resident",
        "toolCall" => %{"kind" => "execute", "rawInput" => %{"CommandLine" => command}},
        "options" => options
      }
    end

    callback = fn call ->
      %{"sessionId" => "resident", "toolCall" => call, "options" => options}
    end

    write = fn path ->
      callback.(%{
        "kind" => "edit",
        "name" => "write_file",
        "rawInput" => %{"Path" => path, "Content" => "fixture"}
      })
    end

    fixtures = [
      fixture.("/usr/bin/touch blocked_marker"),
      fixture.("/usr/bin/touch allowed_marker"),
      %{fixture.("/usr/bin/touch allowed_marker") | "sessionId" => "different"},
      callback.(%{"kind" => "read", "name" => "read_file"}),
      write.("blocked_write"),
      write.("allowed_write"),
      callback.(%{"kind" => "edit", "name" => "write_file"})
    ]

    assert {:ok, %{"answers" => answers, :permission_refused => true}} =
             Conn.request(
               conn,
               "session/prompt",
               %{sessionId: "resident", prompt: [], permissionFixtures: fixtures},
               owner: self(),
               prompt_deadline: :infinity,
               permission_workspace: root
             )

    assert answers == [
             "cancelled",
             "allow-once",
             "cancelled",
             "allow-once",
             "cancelled",
             "allow-once",
             "cancelled"
           ]

    assert {:ok, result} =
             Conn.request(
               conn,
               "session/prompt",
               %{sessionId: "resident", prompt: [], permissionFixtures: [fixture.("true")]},
               owner: self(),
               prompt_deadline: :infinity,
               permission_workspace: root
             )

    assert result["answers"] == ["allow-once"]
    refute Map.has_key?(result, :permission_refused)

    for {tool, predicate} <- [{"Read", "blocked_read"}, {"Grep", "blocked_search"}] do
      File.write!(Path.join(rails, "#{tool}.toml"), """
      [[statute]]
      name = "blocked-#{String.downcase(tool)}"
      on = "tool-call"
      mode = "gate"
      text = "Fixture read or search denied by Rails."
      tool = "#{tool}"
      archetypes = ["*"]
      pattern = "#{predicate}"
      """)
    end

    assert [_, _, _, _] = Tightbeam.Rails.load!(root)

    read = fn path ->
      callback.(%{
        "kind" => "read",
        "name" => "read_file",
        "rawInput" => %{"Path" => path, "StartLine" => 1}
      })
    end

    grep = fn query ->
      callback.(%{
        "kind" => "search",
        "name" => "grep_search",
        "rawInput" => %{"SearchPath" => ".", "Query" => query, "Includes" => ["*.txt"]}
      })
    end

    fixtures = [
      read.("allowed_read"),
      read.("blocked_read"),
      grep.("allowed_search"),
      grep.("blocked_search"),
      callback.(%{"kind" => "read", "name" => "read_file"}),
      callback.(%{"kind" => "search", "name" => "grep_search", "rawInput" => %{"Query" => "."}})
    ]

    assert {:ok, %{"answers" => answers}} =
             Conn.request(
               conn,
               "session/prompt",
               %{sessionId: "resident", prompt: [], permissionFixtures: fixtures},
               owner: self(),
               prompt_deadline: :infinity,
               permission_workspace: root
             )

    assert answers == [
             "allow-once",
             "cancelled",
             "allow-once",
             "cancelled",
             "cancelled",
             "cancelled"
           ]
  end

  @tag :tmp_dir
  test "managed Antigravity cancels permission when the prompt ends during a slow gate",
       %{tmp_dir: root} do
    previous = :persistent_term.get(Tightbeam.Rails, [])
    on_exit(fn -> :persistent_term.put(Tightbeam.Rails, previous) end)
    rails = Path.join(root, "identity/rails")
    File.mkdir_p!(rails)

    File.write!(Path.join(rails, "fixture.toml"), """
    [[statute]]
    name = "slow-fixture"
    on = "tool-call"
    mode = "gate"
    text = "Slow fixture gate."
    tool = "Bash"
    archetypes = ["*"]
    action = "git-stash"
    """)

    File.write!(Path.join(root, "tightbeam"), """
    #!/bin/sh
    touch gate-started
    attempts=0
    while [ ! -f gate-release ] && [ "$attempts" -lt 100 ]; do
      sleep 0.02
      attempts=$((attempts + 1))
    done
    exit 1
    """)

    File.chmod!(Path.join(root, "tightbeam"), 0o700)
    assert [_] = Tightbeam.Rails.load!(root)

    conn =
      start_conn("antigravity_slow_gate",
        callback_policy: :antigravity_managed,
        antigravity_rails: %{home: root, cli_bin: root}
      )

    fixture = %{
      "sessionId" => "resident",
      "toolCall" => %{"kind" => "execute", "rawInput" => %{"CommandLine" => "true"}},
      "options" => [%{"optionId" => "allow-once", "kind" => "allow_once"}]
    }

    for cause <- [:prompt_canceled, :prompt_timeout, :prompt_completed] do
      File.rm(Path.join(root, "gate-started"))
      File.rm(Path.join(root, "gate-release"))

      owner =
        spawn(fn ->
          receive do
            :stop -> :ok
          end
        end)

      on_exit(fn -> send(owner, :stop) end)

      deadline =
        if cause == :prompt_timeout,
          do: System.monotonic_time(:millisecond) + 1_200,
          else: :infinity

      prompt =
        Task.async(fn ->
          Conn.request(
            conn,
            "session/prompt",
            %{
              sessionId: "resident",
              prompt: [],
              permissionFixtures: [fixture],
              reportPermissionFixture: true,
              finishBeforePermission: cause == :prompt_completed
            },
            owner: owner,
            prompt_deadline: deadline,
            cancel_grace: 5_000,
            permission_workspace: root
          )
        end)

      assert gate_started?(Path.join(root, "gate-started"), 75)

      successor =
        if cause == :prompt_completed do
          assert {:ok, %{"answers" => []}} = Task.await(prompt)

          Task.async(fn ->
            Conn.request(
              conn,
              "session/prompt",
              %{
                sessionId: "resident",
                prompt: [],
                permissionFixtures: [],
                completionDelayMs: 1_000
              },
              owner: self(),
              prompt_deadline: :infinity,
              permission_workspace: root
            )
          end)
        else
          if cause == :prompt_canceled, do: send(owner, :stop)
          assert_receive {:acp_prompt_cancelling, _, "resident", ^cause}, 1_500
          nil
        end

      File.touch!(Path.join(root, "gate-release"))

      assert_receive {:acp_notification, "fixture/permission", %{"answer" => "cancelled"}},
                     1_000

      if successor do
        assert {:ok, result} = Task.await(successor)
        refute Map.has_key?(result, :permission_refused)
      else
        assert {:error, ^cause} = Task.await(prompt)
      end

      send(owner, :stop)

      assert {:ok, result} =
               Conn.request(
                 conn,
                 "session/prompt",
                 %{sessionId: "resident", prompt: [], permissionFixtures: []},
                 owner: self(),
                 prompt_deadline: :infinity,
                 permission_workspace: root
               )

      refute Map.has_key?(result, :permission_refused)
    end
  end

  defp gate_started?(path, remaining) when remaining > 0 do
    if File.exists?(path) do
      true
    else
      Process.sleep(10)
      gate_started?(path, remaining - 1)
    end
  end

  defp gate_started?(_path, 0), do: false

  test "successful and rejected requests report dispatch only after the write" do
    conn = start_conn("dispatch")
    dispatched = make_ref()

    assert {:ok, %{"protocolVersion" => 1}} =
             Conn.request(conn, "initialize", %{}, notify_dispatched: {self(), dispatched})

    assert_receive {:acp_request_dispatched, ^dispatched, 1}

    rejected = make_ref()

    assert {:error, %{"code" => -32000}} =
             Conn.request(conn, "fail", %{}, notify_dispatched: {self(), rejected})

    assert_receive {:acp_request_dispatched, ^rejected, 2}
    refute_receive {:acp_request_not_dispatched, ^rejected, _reason}
  end

  test "a request against an already closed connection reports not dispatched" do
    conn = start_conn("closed_before_send")
    assert {:ok, %{"protocolVersion" => 1}} = Conn.request(conn, "initialize", %{})

    Conn.close(conn)
    assert :sys.get_state(conn).closed

    not_dispatched = make_ref()

    assert {:error, :closed} =
             Conn.request(conn, "echo", %{}, notify_dispatched: {self(), not_dispatched})

    assert_receive {:acp_request_not_dispatched, ^not_dispatched, :closed}
    refute_receive {:acp_request_dispatched, ^not_dispatched, _request_id}
  end

  test "a port closed after the open-state check reports not dispatched" do
    conn = start_conn("closed_port_race")
    assert {:ok, %{"protocolVersion" => 1}} = Conn.request(conn, "initialize", %{})

    port = :sys.get_state(conn).port
    :ok = :sys.suspend(conn)
    call_ref = make_ref()
    dispatched = make_ref()

    send(
      conn,
      {:"$gen_call", {self(), call_ref},
       {:request, "echo", %{boundary: true}, [notify_dispatched: {self(), dispatched}]}}
    )

    true = Port.close(port)
    :ok = :sys.resume(conn)

    # The raw call skips Conn.request/4, so it sees the carrier that request/4
    # strips for every caller that did not ask for `diagnostic: true`.
    assert_receive {^call_ref, {:error, {:diagnosed, :closed, node}} = reply}

    assert node == %{
             "kind" => "closed",
             "operation" => "echo",
             "origin" => "acp_transport",
             "closedBy" => "send_failed"
           }

    assert Tightbeam.ErrorDiagnostic.classified(reply) == {:error, :closed}
    assert_receive {:acp_request_not_dispatched, ^dispatched, :closed}
    refute_receive {:acp_request_dispatched, ^dispatched, _request_id}

    state = :sys.get_state(conn)
    assert state.closed
    assert state.pending == %{}
    assert state.next_id == 2
  end

  test "notifications reach the subscriber" do
    conn = start_conn("notif")
    # `notify` is fire-and-forget, so with nothing waited on first the budget below covers
    # a `node` spawn as well as the round trip it is about — which is how this went red on
    # the 4-core runner (#59). `initialize` returns on the harness's own reply, so it ends
    # when the boot ends rather than on a clock of ours, and the budget then measures the
    # notification alone.
    assert {:ok, %{"protocolVersion" => 1}} = Conn.request(conn, "initialize", %{})
    Conn.notify(conn, "ping.me", %{})
    assert_receive {:acp_notification, "session/update", %{"note" => "hi"}}, 2_000
  end

  test "server->client permission requests are auto-allowed with the allow option" do
    conn = start_conn("perm")
    assert {:ok, %{"answered" => "allow-once"}} = Conn.request(conn, "ask.back", %{})
  end

  test "strict callback policy cancels permissions and refuses unknown methods" do
    conn = start_conn("strict_perm", callback_policy: :refuse_unhandled)

    assert {:ok, %{"answered" => "cancelled"}} = Conn.request(conn, "ask.back", %{})
    assert {:ok, %{"code" => -32601}} = Conn.request(conn, "ask.unknown", %{})
  end

  test "timeout replies but KEEPS the pending entry until resolution" do
    conn = start_conn("timeout")
    # Same boot barrier as the notification test, and here it also fixes WHY the
    # request below times out: with a cold harness the 100ms expires because
    # `node` has not started, not because "never" went unanswered. The timeout
    # only means what the test says it means once the harness is up.
    assert {:ok, %{"protocolVersion" => 1}} = Conn.request(conn, "initialize", %{})
    assert {:error, :timeout} = Conn.request(conn, "never", %{}, timeout: 100)
    assert map_size(:sys.get_state(conn).pending) == 1
    # adapter eventually answers (via cancel path) -> entry resolves
    Conn.notify(conn, "session/cancel", %{})
    assert eventually(fn -> map_size(:sys.get_state(conn).pending) == 0 end)
  end

  test "an unbounded prompt request stays pending until an event resolves it" do
    conn = start_conn("unbounded")
    assert {:ok, %{"protocolVersion" => 1}} = Conn.request(conn, "initialize", %{})

    task =
      Task.async(fn ->
        Conn.request(conn, "never", %{}, session_id: "sess-unbounded", timeout: :infinity)
      end)

    assert eventually(fn -> map_size(:sys.get_state(conn).pending) == 1 end)
    assert Task.yield(task, 150) == nil

    Task.shutdown(task, :brutal_kill)
    assert_receive {:acp_orphan_resolved, "sess-unbounded"}, 2_000
    assert map_size(:sys.get_state(conn).pending) == 0
  end

  test "requester death sends session/cancel; adapter's eventual answer is the quiescence signal" do
    conn = start_conn("orphan")
    # Same boot barrier as the notification test: everything below is sub-millisecond once
    # the harness is up, and a `node` spawn does not fit anyone's budget under load.
    assert {:ok, %{"protocolVersion" => 1}} = Conn.request(conn, "initialize", %{})

    task =
      Task.async(fn ->
        Conn.request(conn, "never", %{}, session_id: "sess-1", timeout: 60_000)
      end)

    # The request must be REGISTERED before the requester dies, or there is no
    # orphan to resolve and the assertion below waits on something nobody will
    # ever send. Waiting on the pending entry itself is that fact; the sleep it
    # replaces was a guess at how long a Task takes to start.
    assert eventually(fn -> map_size(:sys.get_state(conn).pending) == 1 end)
    Task.shutdown(task, :brutal_kill)

    # conn sends session/cancel for sess-1; fake answers the orphaned request;
    # conn emits quiescence instead of replying to the dead caller.
    assert_receive {:acp_orphan_resolved, "sess-1"}, 2_000
    assert map_size(:sys.get_state(conn).pending) == 0
  end

  test "port exit fails outstanding requests and emits acp_exit" do
    conn = start_conn("exit")
    assert {:ok, %{"protocolVersion" => 1}} = Conn.request(conn, "initialize", %{})
    task = Task.async(fn -> Conn.request(conn, "never", %{}, timeout: 60_000) end)

    # There has to BE an outstanding request for the close to fail one. The boot
    # barrier above means the count can only be the "never" below it.
    assert eventually(fn -> map_size(:sys.get_state(conn).pending) == 1 end)
    Conn.close(conn)
    assert {:error, :closed} = Task.await(task)
  end

  defp eventually(fun, tries \\ 40) do
    cond do
      fun.() ->
        true

      tries == 0 ->
        false

      true ->
        Process.sleep(50)
        eventually(fun, tries - 1)
    end
  end
end
