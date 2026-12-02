defmodule Tightbeam.HarklightMessageView do
  @moduledoc false

  # Preserve the original Agent frames for journal settlement and receipt
  # matching. Convert legacy Progress types when presenting them to a session.
  def send_result(frame) do
    frame
    |> project_message("prepared")
    |> project_message("response")
  end

  def delivered_line(line) do
    case JSON.decode(line) do
      {:ok, %{"kind" => "message", "data" => data} = frame} ->
        case message(data) do
          ^data -> line
          progress -> JSON.encode!(%{frame | "data" => progress})
        end

      _ ->
        line
    end
  end

  defp project_message(frame, key) do
    case frame do
      %{^key => %{"message" => message} = payload} ->
        %{frame | key => %{payload | "message" => message(message)}}

      _ ->
        frame
    end
  end

  defp message(%{"message_type" => "fyi", "progress" => %{}} = message) do
    %{message | "message_type" => "progress"}
  end

  defp message(message), do: message
end
