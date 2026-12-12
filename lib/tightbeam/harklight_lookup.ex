defmodule Tightbeam.HarklightLookup do
  @moduledoc false
  alias Tightbeam.{DB, HarklightAccounts}

  # Select a persisted connection only where a bare reference has multiple
  # matches. A unique reference keeps its historical meaning. Handles and
  # operation IDs remain exact selectors, including unresolved operations.
  def scope(db, params) do
    reference = params[:message_id] || params[:op_id]

    if is_binary(reference) do
      {:ok, rows} =
        DB.query(
          db,
          """
          SELECT DISTINCT json_extract(payload,'$.account'),
            COALESCE(handle,json_extract(payload,'$.handle'),json_extract(payload,'$.request.session_handle'))
          FROM harklight_send_operations
          WHERE opId=?1 OR messageId=?1
            OR json_extract(payload,'$.request.message.message_id')=?1
            OR json_extract(payload,'$.message_id')=?1
          """,
          [reference]
        )

      exact = params[:op_id] || reference

      {:ok, operations} =
        DB.query(
          db,
          """
          SELECT json_extract(payload,'$.account'),
            COALESCE(handle,json_extract(payload,'$.handle'),json_extract(payload,'$.request.session_handle'))
          FROM harklight_send_operations WHERE opId=?1
          """,
          [exact]
        )

      cond do
        operations != [] ->
          {:ok, scope_for(hd(operations))}

        length(rows) <= 1 ->
          {:ok, %{}}

        is_binary(params[:handle]) ->
          {:ok, %{handle: params.handle}}

        Map.has_key?(params, :account) ->
          account = selected_account(params.account)

          if Enum.any?(rows, fn [name, _] -> name == account end),
            do: {:ok, %{account: account}},
            else:
              {:error,
               %{
                 code: "harklight_account_no_match",
                 outcome: "refused",
                 message: "That connection has no matching item."
               }}

        true ->
          matches =
            rows
            |> Enum.map(fn [account, _] -> selector(account) end)
            |> Enum.uniq()
            |> Enum.sort()

          {:error,
           %{
             code: "harklight_item_ambiguous",
             outcome: "refused",
             connections: matches,
             message:
               "This item ID matches multiple connections. Select one with " <>
                 Enum.join(matches, " or ") <> "."
           }}
      end
    else
      {:ok, %{}}
    end
  end

  defp scope_for([account, _handle]), do: %{account: account}
  defp selected_account(""), do: nil

  defp selected_account("default") do
    if Map.has_key?(HarklightAccounts.configured(), "default"), do: "default", else: nil
  end

  defp selected_account(account), do: account

  defp selector(nil) do
    if Map.has_key?(HarklightAccounts.configured(), "default"),
      do: "--account=",
      else: "--account default"
  end

  defp selector(account), do: "--account " <> "'" <> String.replace(account, "'", ~S('\'')) <> "'"
end
