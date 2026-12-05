defmodule Tightbeam.HarklightAgentTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.HarklightAgent

  for {name, function, input, argv} <- [
        {"version", :version_args, [], ["--version"]},
        {"capabilities", :capabilities_args, [], ~w(capabilities --local)},
        {"journal identity", :journal_id_args, [], ["journal-id"]},
        {"retry without journal", :retry_args, ["op"], ~w(retry --op-id op)},
        {"retry with journal", :retry_args, ["op", "journal"],
         ~w(retry --op-id op --journal-id journal)},
        {"session end", :session_args, [:end, "handle"], ~w(session end --session handle)},
        {"pending read prepare", :read_args, ["handle", :prepare],
         ~w(read --session handle --pending --prepare)},
        {"pending read resume", :read_args, ["handle", {:resume, "token"}],
         ~w(read --session handle --pending --resume token)},
        {"listen snapshot", :listen_args, ["handle", :snapshot, false],
         ~w(listen --follow --session handle --snapshot)},
        {"listen after cursor", :listen_args, ["handle", {:after, 4}, false],
         ~w(listen --follow --session handle --after 4)},
        {"listen with expiry exit", :listen_args, ["handle", {:after, 4}, true],
         ~w(listen --follow --session handle --after 4 --on-expired exit)},
        {"listen with Agent expiry recovery", :listen_args,
         ["handle", {:after, 4, :agent_recovers}, true],
         ~w(listen --follow --session handle --after 4)},
        {"message lookup by item", :message_get_args, ["item"], ~w(message-get --item-id item)},
        {"message lookup by legacy sender and message", :message_get_args, ["sender", "message"],
         ~w(message-get --sender-id sender --message-id message)},
        {"messages first page", :messages_args, [nil], ["messages"]},
        {"messages next page", :messages_args, ["page"], ~w(messages --page page)},
        {"advisory acknowledgment", :advisory_ack_args, ["item", "advisory"],
         ~w(advisory-ack --item-id item --advisory-id advisory)},
        {"receipt for an item", :receipt_args, ["item", nil], ~w(receipt --item-id item)},
        {"receipt for an entry", :receipt_args, ["item", "entry"],
         ~w(receipt --item-id item --entry-id entry)},
        {"receipt attribution", :receipt_args, [~w(receipt --item-id item), "Agent Name", false],
         ~w(receipt --item-id item --agent) ++ ["Agent Name"]},
        {"rerouted receipt attribution", :receipt_args,
         [~w(receipt --item-id item --entry-id entry), "Agent Name", true],
         ~w(receipt --item-id item --entry-id entry --agent) ++ ["Agent Name", "--rerouted"]},
        {"reply", :reply_args, ["item", "entry", "Reply text"],
         ~w(reply --item-id item --in-reply-to entry --body) ++ ["Reply text"]},
        {"result", :result_args, ["item", "applied"], ~w(result --item-id item --status applied)},
        {"progress without note", :progress_args, ["handle", "item", 35, "Working", nil],
         ~w(progress --session handle --request item --percent 35 --stage Working)},
        {"progress with note", :progress_args, ["handle", "item", 35, "Working", "A note"],
         ~w(progress --session handle --request item --percent 35 --stage Working --note) ++
           ["A note"]},
        {"retract without entry", :retract_args, ["item", nil], ~w(retract --item-id item)},
        {"retract with entry", :retract_args, ["item", "entry"],
         ~w(retract --item-id item --in-reply-to entry)},
        {"revise with choices", :revise_args,
         [
           "item",
           %{base_revision: 3, title: "New title", body: "New body", in_reply_to: "entry"},
           ["Yes", "No"]
         ],
         ~w(revise --item-id item --base-revision 3 --title) ++
           [
             "New title",
             "--body",
             "New body",
             "--in-reply-to",
             "entry",
             "--choice",
             "Yes",
             "--choice",
             "No"
           ]},
        {"revise clearing choices", :revise_args,
         ["item", %{base_revision: 3, title: "New title", clear_choices: true}, []],
         ~w(revise --item-id item --base-revision 3 --title) ++ ["New title", "--clear-choices"]},
        {"send execute", :send_args, [{:execute, "op"}], ~w(send --execute --op-id op)},
        {"saved write with original operation", :operation_args,
         [~w(receipt --item-id item --agent owner --rerouted), "saved"],
         ~w(receipt --item-id item --agent owner --rerouted --op-id saved)}
      ] do
    @function function
    @input input
    @argv argv

    test "#{name} retains its argument order" do
      assert apply(HarklightAgent, @function, @input) == @argv
    end
  end

  test "send preparation keeps the carrier, optional and repeated flags in order" do
    input = %{
      session: "handle",
      sender: "sender",
      title: "A title",
      answer_ui: "chat",
      message_kind: "status",
      importance: "high",
      stake: "A stake",
      by_when: "tomorrow",
      reply: true,
      body: "A body",
      progress: 0,
      progress_stage: "Starting",
      progress_note: "A note",
      choices: ["Yes", "No"],
      files: ["first file", "second file"]
    }

    assert HarklightAgent.send_args({:prepare, input, ["old", "older"], "op", "fyi"}) == [
             "send",
             "--prepare",
             "--op-id",
             "op",
             "--session",
             "handle",
             "--sender-id",
             "sender",
             "--title",
             "A title",
             "--type",
             "fyi",
             "--answer-ui",
             "chat",
             "--kind",
             "status",
             "--importance",
             "high",
             "--stake",
             "A stake",
             "--by-when",
             "tomorrow",
             "--reply",
             "--body",
             "A body",
             "--progress",
             "0",
             "--progress-stage",
             "Starting",
             "--progress-note",
             "A note",
             "--choice",
             "Yes",
             "--choice",
             "No",
             "--file",
             "first file",
             "--file",
             "second file",
             "--supersedes",
             "old",
             "--supersedes",
             "older"
           ]

    minimal = %{
      input
      | answer_ui: nil,
        message_kind: nil,
        importance: nil,
        stake: nil,
        by_when: nil,
        reply: false,
        body: nil,
        progress: nil,
        progress_note: nil,
        choices: [],
        files: []
    }

    assert HarklightAgent.send_args({:prepare, minimal, [], "op", "request"}) ==
             ~w(send --prepare --op-id op --session handle --sender-id sender --title) ++
               ["A title", "--type", "request"]

    choice_request = %{minimal | choices: ["Approve"], reply: true}
    args = HarklightAgent.send_args({:prepare, choice_request, [], "op", "request"})
    refute "--reply" in args
    assert Enum.take(args, -2) == ["--choice", "Approve"]

    open_question = %{minimal | reply: true}
    assert "--reply" in HarklightAgent.send_args({:prepare, open_question, [], "op", "request"})

    ui_question = %{minimal | answer_ui: "screen.json"}
    args = HarklightAgent.send_args({:prepare, ui_question, [], "op", "request"})
    assert Enum.take(args, -2) == ["--answer-ui", "screen.json"]
    refute "--reply" in args
  end

  @tag :tmp_dir
  test "lookup uses PATH in order and runners preserve the command environment", %{tmp_dir: tmp} do
    first = Path.join(tmp, "first")
    second = Path.join(tmp, "second")
    File.mkdir_p!(first)
    File.mkdir_p!(second)
    first_executable = Path.join(first, "harklight-agent")
    second_executable = Path.join(second, "harklight-agent")
    previous_path = System.fetch_env!("PATH")
    env_key = "HARKLIGHT_AGENT_WRAPPER_TEST_VALUE"
    previous_value = System.get_env(env_key)

    on_exit(fn ->
      System.put_env("PATH", previous_path)

      if previous_value,
        do: System.put_env(env_key, previous_value),
        else: System.delete_env(env_key)
    end)

    System.put_env("PATH", first <> ":" <> second)
    System.put_env(env_key, "inherited value")

    assert HarklightAgent.find_executable() == nil
    assert HarklightAgent.runner([], "harklight_cli_missing") == {:error, "harklight_cli_missing"}
    assert HarklightAgent.runner([], :pending) == {:error, :pending}
    injected = fn args -> {inspect(args), 9} end
    assert HarklightAgent.runner([runner: injected], :pending) == {:ok, injected}

    for executable <- [first_executable, second_executable] do
      File.write!(executable, """
      #!/bin/sh
      printf '%s\n' "$0" "$PWD" "$HARKLIGHT_AGENT_WRAPPER_TEST_VALUE" "$@"
      printf '%s\n' 'from stderr' >&2
      exit 7
      """)
    end

    File.chmod!(second_executable, 0o755)
    assert HarklightAgent.find_executable() == second_executable
    assert {:ok, runner} = HarklightAgent.runner([], :pending)
    File.chmod!(first_executable, 0o755)
    assert HarklightAgent.find_executable() == first_executable

    assert runner.(HarklightAgent.result_args("item with spaces", "applied")) ==
             {Enum.join(
                [
                  second_executable,
                  File.cwd!(),
                  "inherited value",
                  "result",
                  "--item-id",
                  "item with spaces",
                  "--status",
                  "applied",
                  "from stderr",
                  ""
                ],
                "\n"
              ), 7}
  end
end
