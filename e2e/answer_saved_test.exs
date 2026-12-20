defmodule Tightbeam.E2E.AnswerSavedTest do
  # An answer is never lost while its turn says delivered, when part of what is
  # saved with it fails. Triggers added to the sandbox's database make the save
  # fail; the gateway, the engine and the adapter are real. The code under test
  # is shared by every harness, so one leg runs it.
  use Tightbeam.E2E.Case, area: "converse", harnesses: ["codex"]

  alias Tightbeam.ClientE2E.{SimClient, Substrate}
  alias Tightbeam.E2E.Scripted

  @moduletag timeout: 15 * 60_000

  test "an answer survives a failing side record, and no turn is delivered without one",
       context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0"])

    Scripted.script!(ctx.sandbox.scripted, %{
      "rules" =>
        for(
          word <- ~w(notice status unsaved after),
          do: %{
            "id" => word,
            "when" => %{"text" => "ask-#{word}"},
            "reply" => %{"text" => "answer-#{word}"}
          }
        ),
      "default" => %{"text" => "OK"}
    })

    # A second turn for the same message leaves it unclear which turn the
    # answer's change notice belongs to.
    ctx =
      answered_despite(ctx, "notice", """
      AFTER INSERT ON messages WHEN NEW.content='answer-notice'
      BEGIN
        INSERT INTO turns (sessionKey,messageId,origin,prompt,status,createdAt,endedAt,publishedAt)
        VALUES (NEW.sessionKey,NEW.replyToMessageId,'user:e2e','x','canceled',1,1,1);
      END
      """)

    # The session's own status cannot be written when the turn ends.
    ctx =
      answered_despite(ctx, "status", """
      BEFORE UPDATE OF mechanicalStatus ON sessions WHEN NEW.mechanicalStatus='idle'
      BEGIN SELECT RAISE(ABORT,'e2e refuses the status'); END
      """)

    # The answer itself cannot be written.
    trigger!(ctx, "unsaved", """
    BEFORE INSERT ON messages WHEN NEW.content='answer-unsaved'
    BEGIN SELECT RAISE(ABORT,'e2e refuses the answer'); END
    """)

    mark = SimClient.mark(ctx.client)
    {:ok, client, id} = SimClient.post(ctx.client, ctx.main_key, "ask-unsaved")

    # Read the socket while the lane manager's periodic pass ends the turn,
    # so the client answers WebSocket pings during the wait.
    assert {:ok, _marker, client} = SimClient.await(client, mark, &failed_marker?/1, 300_000)

    assert {:ok, %{"status" => "failed_unknown"}} =
             Substrate.await_turn_terminal(ctx.base_dir, id, 60_000)

    assert contents(ctx, "answer-unsaved") == []
    drop!(ctx, "unsaved")

    # The session goes on.
    ctx = answered(%{ctx | client: client}, "after")
    assert_rows(ctx, rows)
  end

  defp answered_despite(ctx, word, trigger) do
    trigger!(ctx, word, trigger)
    ctx = answered(ctx, word)
    drop!(ctx, word)
    ctx
  end

  # The turn is delivered, and its answer is stored once and reaches the open chat.
  defp answered(ctx, word) do
    mark = SimClient.mark(ctx.client)
    {:ok, client, id} = SimClient.post(ctx.client, ctx.main_key, "ask-#{word}")

    assert {:ok, %{"status" => "delivered"}} =
             Substrate.await_turn_terminal(ctx.base_dir, id, 180_000)

    assert contents(ctx, "answer-#{word}") == ["answer-#{word}"]

    assert {:ok, _frame, client} =
             SimClient.await(
               client,
               mark,
               &match?(%{"content" => "answer-" <> ^word}, SimClient.message(&1)),
               30_000
             )

    %{ctx | client: client}
  end

  defp failed_marker?(frame) do
    case SimClient.message(frame) do
      %{"content" => content} -> content =~ "[turn failed]"
      _ -> false
    end
  end

  defp contents(ctx, answer) do
    for %{"content" => ^answer} <- Substrate.messages(ctx.base_dir, ctx.main_key), do: answer
  end

  defp trigger!(ctx, name, body), do: sql!(ctx, "CREATE TRIGGER e2e_#{name} #{body}")
  defp drop!(ctx, name), do: sql!(ctx, "DROP TRIGGER e2e_#{name}")

  defp sql!(ctx, sql) do
    path = Path.join(ctx.base_dir, "state.db")

    assert {"", 0} =
             System.cmd("sqlite3", ["-cmd", ".timeout 10000", path, sql], stderr_to_stdout: true)
  end
end
