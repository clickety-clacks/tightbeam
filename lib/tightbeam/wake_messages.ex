defmodule Tightbeam.WakeMessages do
  @moduledoc false

  def prompt_sql(wake \\ "wakes") do
    """
    COALESCE((SELECT message.prompt
      FROM wake_message_links link
      JOIN wake_messages message ON message.messageId=link.messageId
      WHERE link.wakeId=#{wake}.wakeId), #{wake}.prompt)
    """
    |> String.trim()
  end
end
