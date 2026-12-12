defmodule Tightbeam.Reminders do
  @moduledoc "Reminder wording from the published identity, with shipped defaults."

  require Logger

  alias Tightbeam.DB.Txn

  @fields %{
    "terminal-action" =>
      ~w(child_assignment_id source_kind source_token notice_id child_session child_session_state your_last_activity child_finished),
    "work-item-routing" => ~w(work_item_id title),
    "work-item-slate" => ~w(work_item_id),
    "critical-lease-retire" => ~w(reason hard_deadline retry_owner retry_deadline),
    "identity-staleness" => ~w(late_count revision),
    "remedy-pending" => ~w(rule subject)
  }

  def render(%Txn{} = txn, kind, values) do
    base =
      Enum.find_value(Txn.q(txn, "PRAGMA database_list"), fn
        [_, "main", path] when is_binary(path) and path != "" -> Path.dirname(path)
        _ -> nil
      end)

    render(base, kind, values)
  end

  def render(base, kind, values) do
    allowed = Map.fetch!(@fields, kind)
    values = Map.new(values, fn {key, value} -> {to_string(key), to_string(value)} end)
    template = published(base, kind) || default(kind)

    Regex.replace(~r/\{([^{}]+)\}/u, template, fn original, name ->
      if name in allowed, do: Map.get(values, name, original), else: original
    end)
  end

  def render_db(db, kind, values) do
    {:ok, text} = Tightbeam.DB.transaction(db, &render(&1, kind, values))
    text
  end

  def default(kind) do
    Map.fetch!(@fields, kind)

    :tightbeam
    |> :code.priv_dir()
    |> Path.join("reminders/#{kind}.md")
    |> File.read!()
  end

  defp published(nil, _kind), do: nil

  defp published(base, kind) do
    if File.dir?(Path.join(base, "identity")) do
      bytes = Tightbeam.Identity.published_file_bytes!(base, "reminders/#{kind}.md")

      cond do
        not String.valid?(bytes) ->
          Logger.warning("Published reminder template #{kind} is not valid UTF-8; using default")
          nil

        String.trim(bytes) != "" ->
          bytes

        true ->
          nil
      end
    end
  rescue
    error in ErlangError ->
      unless error.original == :enoent do
        Logger.warning(
          "Published reminder template #{kind} read failed (#{inspect(error.__struct__)})"
        )
      end

      nil

    error in RuntimeError ->
      unless missing_published_override?(error.message) do
        Logger.warning(
          "Published reminder template #{kind} read failed (#{inspect(error.__struct__)})"
        )
      end

      nil

    error ->
      Logger.warning(
        "Published reminder template #{kind} read failed (#{inspect(error.__struct__)})"
      )

      nil
  end

  defp missing_published_override?(message) when is_binary(message) do
    String.contains?(message, [
      "does not exist in",
      "exists on disk, but not in",
      "invalid object name",
      "not a git repository"
    ])
  end

  defp missing_published_override?(_), do: false

  def activity(nil, _now), do: "none recorded"

  def activity(at, now) do
    stamp = at |> DateTime.from_unix!(:millisecond) |> Calendar.strftime("%Y-%m-%d %H:%M UTC")
    minutes = div(max(now - at, 0), 60_000)
    "#{stamp} (#{minutes} #{if minutes == 1, do: "minute", else: "minutes"} ago)"
  end
end
