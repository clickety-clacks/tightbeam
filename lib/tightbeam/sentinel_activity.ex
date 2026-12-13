defmodule Tightbeam.SentinelActivity do
  @moduledoc "Counts retained Discord messages without exposing their contents."
  alias Tightbeam.DB

  @event "sentinels/discord/message"

  def read(db, params, owner) do
    guild = params[:guild]
    channels = params[:channels] || []
    from = params[:from]
    until = params[:until]

    cond do
      not (is_binary(guild) and guild != "") ->
        %{code: "invalid", message: "activity requires a guild"}

      not (is_list(channels) and Enum.all?(channels, &(is_binary(&1) and &1 != ""))) ->
        %{code: "invalid", message: "activity channels must be nonempty strings"}

      not (is_integer(from) and is_integer(until) and from <= until) ->
        %{
          code: "invalid",
          message: "activity requires integer from <= until (epoch milliseconds)"
        }

      true ->
        counts(db, guild, Enum.sort(Enum.uniq(channels)), from, until, owner)
    end
  end

  defp counts(db, guild, channels, from, until, owner) do
    # Select each visible message's first retained occurrence BEFORE applying
    # the window, so a duplicate in a later window cannot count it again.
    {:ok, rows} =
      DB.query(
        db,
        """
        WITH first_messages AS (
          SELECT MIN(id) AS id FROM condition_facts
          WHERE kind=?1 AND (ownerUserId IS NULL OR ownerUserId=?2)
            AND json_extract(payload,'$.guild')=?3
            AND (?4='[]' OR json_extract(payload,'$.channel') IN
              (SELECT value FROM json_each(?4)))
          GROUP BY json_extract(payload,'$.channel'), json_extract(payload,'$.message')
        )
        SELECT json_extract(f.payload,'$.channel'), COUNT(*)
        FROM condition_facts f JOIN first_messages m ON f.id=m.id
        WHERE f.ts>=?5 AND f.ts<?6
        GROUP BY json_extract(f.payload,'$.channel')
        ORDER BY json_extract(f.payload,'$.channel')
        """,
        [@event, owner, guild, JSON.encode!(channels), from, until]
      )

    %{
      event: @event,
      window: %{from: from, until: until},
      scope: %{guild: guild, channels: channels},
      total: Enum.reduce(rows, 0, fn [_, count], sum -> sum + count end),
      channels: Enum.map(rows, fn [channel, count] -> %{channel: channel, count: count} end)
    }
  end
end
