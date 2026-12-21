defmodule Tightbeam.HarklightAgent do
  @moduledoc false

  alias Tightbeam.{BundledHarklightAgent, HarklightAccounts, HarklightChild}

  # A packaged Tightbeam runs only the Agent it ships, never one on PATH. A
  # source checkout has no payload and finds harklight-agent on PATH.
  def find_executable do
    case bundled_path() do
      nil -> System.find_executable("harklight-agent")
      path -> if File.regular?(path), do: path
    end
  end

  defdelegate bundled_path, to: BundledHarklightAgent, as: :path
  defdelegate missing_message, to: BundledHarklightAgent

  # `:harklight_account` names the connection; absent or nil is the default.
  def runner(opts, missing_error) do
    account = Keyword.get(opts, :harklight_account)

    with {:ok, env} <- HarklightAccounts.agent_env(account) do
      case Keyword.get(opts, :runner) do
        fun when is_function(fun, 1) ->
          {:ok, fun}

        fun when is_function(fun, 2) ->
          {:ok, fn args -> fun.(args, account) end}

        nil ->
          case find_executable() do
            nil -> {:error, missing_error}
            executable -> {:ok, fn args -> run(executable, args, env) end}
          end
      end
    end
  end

  # Direct calls keep System.cmd's inherited environment and working directory;
  # a named account's settings are applied over that environment. Callers decode
  # the Agent's stdout. Its stderr, such as a note that an upgrade could not
  # refresh the Harklight skill, is kept apart and follows stdout only when the
  # command failed or stdout does not decode, so diagnostics still carry it.
  def run(executable, args, env \\ []) do
    stderr =
      Path.join(
        System.tmp_dir!(),
        "tightbeam-harklight-#{Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)}.stderr"
      )

    try do
      {stdout, status} =
        System.cmd("/bin/sh", ["-c", ~s(exec "$@" 2>"$0"), stderr, executable | args], env: env)

      case File.read(stderr) do
        {:ok, errors} when errors != "" ->
          if status == 0 and decodes?(stdout),
            do: {stdout, status},
            else: {stdout <> errors, status}

        _ ->
          {stdout, status}
      end
    after
      File.rm(stderr)
    end
  end

  defp decodes?(output) do
    match?({:ok, _}, JSON.decode(output)) or
      case String.split(output, "\n", trim: true) |> Enum.reject(&(String.trim(&1) == "")) do
        [] -> false
        lines -> Enum.all?(lines, &match?({:ok, _}, JSON.decode(&1)))
      end
  end

  # Listener calls go through the manager's custody and lifetime-lock path.
  @feed_admission_timeout 30_000

  def launch_feed(manager, handle, executable, args) do
    with {:ok, token, opts} <-
           GenServer.call(manager, {:launch_child, handle}, @feed_admission_timeout) do
      opts =
        Keyword.put(opts, :register_port, fn port ->
          GenServer.call(manager, {:listener_port, handle, token, port}, @feed_admission_timeout)
        end)

      result = open_feed(handle, executable, args, opts)

      try do
        case GenServer.call(
               manager,
               {:launch_result, handle, token, result},
               @feed_admission_timeout
             ) do
          {:ok, _, _, _} = success ->
            success

          error ->
            close_unregistered_feed(result)
            error
        end
      catch
        :exit, reason ->
          close_unregistered_feed(result)
          exit(reason)
      end
    end
  end

  defp close_unregistered_feed({:ok, port, _initial}) do
    HarklightChild.request_stop(port)
    if Port.info(port), do: Port.close(port)
  end

  defp close_unregistered_feed({:error, _}), do: :ok

  def open_feed(handle, executable, args, opts),
    do: HarklightChild.open({:handle, handle}, executable, args, opts)

  def collect_feed(port, initial, admission \\ :waiting),
    do: HarklightChild.collect(port, initial, admission)

  def version_args, do: ["--version"]
  def capabilities_args, do: ["capabilities", "--local"]
  def journal_id_args, do: ["journal-id"]

  def retry_args(op_id), do: operation_args(["retry"], op_id)
  def retry_args(op_id, journal_id), do: retry_args(op_id) ++ ["--journal-id", journal_id]

  def retry_journal_id(["retry", "--op-id", _key, "--journal-id", id]), do: id
  def retry_journal_id(_args), do: nil

  def operation_args(args, op_id), do: args ++ ["--op-id", op_id]

  def session_args(:end, handle), do: ["session", "end", "--session", handle]

  def read_args(handle, :prepare), do: ["read", "--session", handle, "--pending", "--prepare"]

  def read_args(handle, {:resume, token}),
    do: ["read", "--session", handle, "--pending", "--resume", token]

  def listen_args(handle, start, stops_on_expiry?),
    do: ["listen", "--follow", "--session", handle | feed_args(start, stops_on_expiry?)]

  defp feed_args({:after, rev}, true), do: ["--after", to_string(rev), "--on-expired", "exit"]
  defp feed_args({:after, rev}, false), do: ["--after", to_string(rev)]
  defp feed_args({:after, rev, :agent_recovers}, _), do: ["--after", to_string(rev)]
  defp feed_args(:snapshot, _), do: ["--snapshot"]

  def message_get_args(item), do: ["message-get", "--item-id", item]

  def message_get_args(sender, message),
    do: ["message-get", "--sender-id", sender, "--message-id", message]

  def messages_args(token), do: if(token, do: ["messages", "--page", token], else: ["messages"])

  def advisory_ack_args(item, advisory),
    do: ["advisory-ack", "--item-id", item, "--advisory-id", advisory]

  def receipt_args(item, nil), do: ["receipt", "--item-id", item]
  def receipt_args(item, entry), do: ["receipt", "--item-id", item, "--entry-id", entry]

  def receipt_args(args, agent, rerouted?) do
    args = args ++ ["--agent", agent]
    if rerouted?, do: args ++ ["--rerouted"], else: args
  end

  def show_args(item, chat?),
    do: ["show", "--item-id", item] ++ if(chat?, do: ["--chat"], else: [])

  def reply_args(item, entry, body),
    do: ["reply", "--item-id", item, "--in-reply-to", entry, "--body", body]

  def result_args(item, status), do: ["result", "--item-id", item, "--status", status]

  def progress_args(
        handle,
        item,
        percent,
        stage,
        note,
        next_update_due \\ nil,
        plan_json \\ nil,
        blocked \\ nil
      ) do
    args = [
      "progress",
      "--session",
      handle,
      "--request",
      item
    ]

    args =
      if is_nil(percent),
        do: args,
        else: args ++ ["--percent", to_string(percent), "--stage", stage]

    args = if is_nil(note), do: args, else: args ++ ["--note", note]

    args
    |> progress_plan_args(plan_json)
    |> blocked_args(blocked)
    |> next_update_due_args(next_update_due)
  end

  # Passed through as given (an RFC 3339 time or a duration such as 6h); the
  # Agent parses it.
  defp progress_plan_args(args, nil), do: args
  defp progress_plan_args(args, value), do: args ++ ["--progress-plan-json", value]
  defp blocked_args(args, nil), do: args
  defp blocked_args(args, reason), do: args ++ ["--blocked=#{reason}"]

  defp next_update_due_args(args, nil), do: args
  defp next_update_due_args(args, value), do: args ++ ["--next-update-due", value]

  def retract_args(item, entry), do: reply_target_args(["retract", "--item-id", item], entry)

  def revise_args(item, params, choices) do
    args = [
      "revise",
      "--item-id",
      item,
      "--base-revision",
      to_string(params.base_revision)
    ]

    args = if params[:title], do: args ++ ["--title", params.title], else: args
    args = if params[:body], do: args ++ ["--body", params.body], else: args
    args = if params[:clear_choices], do: args ++ ["--clear-choices"], else: args
    args = reply_target_args(args, params[:in_reply_to])

    Enum.reduce(choices, args, fn choice, acc -> acc ++ ["--choice", choice] end)
    |> memento_update_args(params)
  end

  defp reply_target_args(args, nil), do: args
  defp reply_target_args(args, entry), do: args ++ ["--in-reply-to", entry]

  def send_args({:execute, op_id}), do: ["send", "--execute", "--op-id", op_id]

  def send_args({:prepare, input, supersedes, op_id, agent_type}) do
    args = [
      "send",
      "--prepare",
      "--op-id",
      op_id,
      "--session",
      input.session,
      "--sender-id",
      input.sender,
      "--title",
      input.title
    ]

    args = if is_nil(agent_type), do: args, else: args ++ ["--type", agent_type]

    args =
      if is_binary(input[:display_name]),
        do: args ++ ["--display-name=#{input.display_name}"],
        else: args

    args = if input.answer_ui, do: args ++ ["--answer-ui", input.answer_ui], else: args

    args =
      if input[:choice_groups_path],
        do: args ++ ["--choice-groups-json", input.choice_groups_path],
        else: args

    args = if input.message_kind, do: args ++ ["--kind", input.message_kind], else: args
    args = if input.importance, do: args ++ ["--importance", input.importance], else: args
    args = if is_nil(input[:ask]), do: args, else: args ++ ["--ask=#{input.ask}"]
    args = if input.stake, do: args ++ ["--stake", input.stake], else: args
    args = if input.by_when, do: args ++ ["--by-when", input.by_when], else: args
    args = thread_args(args, input[:thread])

    args =
      if input.reply and not (agent_type == "request" and input.choices != []),
        do: args ++ ["--reply"],
        else: args

    args = if input.body, do: args ++ ["--body", input.body], else: args

    args =
      if is_nil(input.progress),
        do: args,
        else:
          args ++
            ["--progress", to_string(input.progress), "--progress-stage", input.progress_stage]

    args =
      if is_nil(input.progress_note),
        do: args,
        else: args ++ ["--progress-note", input.progress_note]

    args =
      args
      |> progress_plan_args(input[:progress_plan_json])
      |> blocked_args(input[:blocked])
      |> next_update_due_args(input[:next_update_due])

    args = Enum.reduce(input.choices, args, fn choice, acc -> acc ++ ["--choice", choice] end)
    args = Enum.reduce(input.files, args, fn file, acc -> acc ++ ["--file", file] end)

    Enum.reduce(supersedes, args, fn id, acc -> acc ++ ["--supersedes", id] end)
    |> memento_args(input[:mementos])
  end

  # Passed through as given; `=` keeps a value that starts with a dash a value.
  defp thread_args(args, nil), do: args
  defp thread_args(args, value), do: args ++ ["--thread=#{value}"]

  defp memento_args(args, nil), do: args

  defp memento_args(args, values),
    do: Enum.reduce(values, args, fn value, acc -> acc ++ ["--memento", value] end)

  def memento_update_args(args, params) do
    args = memento_args(args, params[:mementos])

    if params[:clear_mementos] == true or params[:mementos] == [],
      do: args ++ ["--clear-mementos"],
      else: args
  end
end
