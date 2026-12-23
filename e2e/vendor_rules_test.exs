defmodule Tightbeam.E2E.VendorRulesTest do
  # An organization writes its own rule about which AI vendor a reviewer runs
  # on, from the facts Tightbeam keeps. The rules are the examples in
  # docs/saved-rules. Real Codex and Claude sessions run turns and move between
  # the two harnesses; assignments and attests go through the packaged CLI with
  # each session's own credential.
  use Tightbeam.E2E.Case, area: "rules", harnesses: ["codex"]

  import Tightbeam.E2E.Accounts, only: [await: 1, cli!: 2]

  alias Tightbeam.ClientE2E.Substrate
  alias Tightbeam.E2E.{Sandbox, Scripted}

  @moduletag timeout: 30 * 60_000
  @examples Path.expand("../docs/saved-rules", __DIR__)
  @completion_rule "cross-vendor-review-on-completion"
  @assign_rule "cross-vendor-review-on-assign"
  @slow_seconds 45

  test "an organization's rule can require a reviewer on another vendor", context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0"])

    Scripted.script!(ctx.sandbox.scripted, %{
      "rules" => [
        %{
          "id" => "slow",
          "when" => %{"text" => "SLOW-TURN"},
          "reply" => %{"text" => "one\ntwo\nthree\n", "slow" => @slow_seconds}
        }
      ],
      "default" => %{"text" => "OK"}
    })

    # Each session has run a turn on the harness it was hired on.
    openai = session!(ctx, "openai-reviewer", "codex")
    anthropic = session!(ctx, "anthropic-reviewer", "claude")
    writer = session!(ctx, "writer", "codex")

    # With no such rule, a same-vendor review is as good as any.
    free = assign!(ctx, writer, "No rule")
    review!(ctx, openai, free)
    complete!(ctx, writer, free)

    ctx = restart_with_rule!(ctx, @completion_rule)

    # Same vendor: refused. Then a reviewer on the other vendor: passes.
    plain = assign!(ctx, writer, "Plain")
    review!(ctx, openai, plain)
    refused!(ctx, writer, plain)
    review!(ctx, anthropic, plain)
    complete!(ctx, writer, plain)

    # A writer that moved from one vendor to the other has used both, also
    # after it moves back: only its turns show the vendor in between.
    moved = assign!(ctx, writer, "Moved")
    move!(ctx, writer, "claude")
    turn!(ctx, writer)
    review!(ctx, anthropic, moved)
    refused!(ctx, writer, moved)
    review!(ctx, openai, moved)
    refused!(ctx, writer, moved)
    move!(ctx, writer, "codex")
    refused!(ctx, writer, moved)
    review!(ctx, anthropic, moved)
    refused!(ctx, writer, moved)

    # That earlier work on the other vendor does not count for an assignment
    # opened later, nor do turns run while an assignment is closed.
    later = assign!(ctx, writer, "Later")
    review!(ctx, anthropic, later)
    complete!(ctx, writer, later)
    move!(ctx, writer, "claude")
    turn!(ctx, writer)
    move!(ctx, writer, "codex")
    cli!(ctx, ["reopen-assignment", later, "--reason", "One more change"])
    complete!(ctx, writer, later)

    # A reviewer asked to move during the turn it files in stays on its vendor
    # until the turn ends, and its verdict keeps that vendor after the move.
    mover = session!(ctx, "moving-reviewer", "claude")
    kept = assign!(ctx, writer, "Kept")
    card = review_card!(ctx, mover, kept)
    cli!(ctx, ["wake", "--session", mover, "--prompt", "SLOW-TURN"])
    assert await(fn -> running?(ctx, mover) end), "the slow turn did not start"
    tuned = tune!(ctx, mover, "codex")
    assert tuned["applies"] == "after_turn", inspect(tuned)
    verdict = file!(ctx, mover, card)
    assert running?(ctx, mover), "the slow turn ended before the verdict was filed"
    assert verdict_provider(ctx, verdict) == provider(ctx, anthropic)
    assert await(fn -> provider(ctx, mover) == provider(ctx, openai) end), "never moved"
    turn!(ctx, mover)
    complete!(ctx, writer, kept)

    # Custody moves to another session. What the earlier holder used still
    # counts, though the new holder never used it.
    successor = session!(ctx, "successor", "codex")
    given = assign!(ctx, writer, "Given")
    move!(ctx, writer, "claude")
    turn!(ctx, writer)
    transfer!(ctx, writer, successor, given)
    turn!(ctx, successor)
    review!(ctx, anthropic, given)
    refused!(ctx, successor, given)

    # What the new holder used before it took over does not count, though the
    # assignment was already open.
    move!(ctx, writer, "codex")
    taken = assign!(ctx, writer, "Taken")
    late = session!(ctx, "late-successor", "claude")
    move!(ctx, late, "codex")
    transfer!(ctx, writer, late, taken)
    turn!(ctx, late)
    review!(ctx, anthropic, taken)
    complete!(ctx, late, taken)

    # A verdict stored without a vendor is unknown, and is not refused.
    unknown = assign!(ctx, writer, "Unknown")
    unknown_verdict = review!(ctx, openai, unknown)
    refused!(ctx, writer, unknown)

    # A card opened before the assign rule, for a reviewer it would refuse.
    early = assign!(ctx, writer, "Early")

    ctx =
      restart_with_rule!(ctx, @assign_rule, fn ->
        write_state!(ctx, "UPDATE attests SET byProvider=NULL WHERE id='#{unknown_verdict}'")
      end)

    complete!(ctx, writer, unknown)

    # The early rule refuses to assign the review at all.
    {out, code} = cli(ctx, ctx.sandbox.dir, review_args(openai, early) ++ as_user(ctx))
    assert code != 0 and out =~ @assign_rule, out
    review!(ctx, anthropic, early)
    complete!(ctx, writer, early)

    assert_rows(ctx, rows)
  end

  defp session!(ctx, name, harness) do
    out =
      cli!(
        ctx,
        ["spawn", "--display", "E2E #{name}", "--name", "e2e:#{name}"] ++ engine(ctx, harness)
      )

    spawned = JSON.decode!(out)
    key = spawned["sessionKey"] || get_in(spawned, ["session", "sessionKey"])
    assert is_binary(key), "spawn returned no session: #{out}"
    turn!(ctx, key)
    key
  end

  defp engine(ctx, "codex"),
    do: ["--harness", "codex", "--model", ctx.leg.model, "--effort", "medium"]

  defp engine(_ctx, "claude"), do: ["--harness", "claude", "--model", "claude-haiku-5-5"]

  defp turn!(ctx, session) do
    before = delivered(ctx, session)
    cli!(ctx, ["wake", "--session", session, "--prompt", "Say OK"])

    assert await(fn -> delivered(ctx, session) > before and not running?(ctx, session) end),
           "no turn finished on #{session}: #{inspect(turns(ctx, session))}"
  end

  defp move!(ctx, session, harness) do
    tune!(ctx, session, harness)
    assert await(fn -> harness(ctx, session) == harness end), "#{session} never moved"
  end

  defp tune!(ctx, session, harness),
    do: JSON.decode!(cli!(ctx, ["tune", "--session", session] ++ engine(ctx, harness)))

  defp transfer!(ctx, from, to, assignment) do
    args = ["--from", from, "--to", to, "--key", "transfer-#{assignment}"]
    cli!(ctx, ["session-custody-transfer" | args])

    assert [%{"holderKey" => ^to}] =
             query(ctx, "SELECT holderKey FROM assignments WHERE id='#{assignment}'")
  end

  defp assign!(ctx, holder, subject) do
    args = ["assign", "--session", holder, "--subject", subject, "--effect-kind", "code"]
    assignment_id!(cli!(ctx, args))
  end

  defp review_args(reviewer, reviewed),
    do: ["assign", "--session", reviewer, "--subject", "Review", "--reviews", reviewed]

  defp review_card!(ctx, reviewer, reviewed),
    do: assignment_id!(cli!(ctx, review_args(reviewer, reviewed)))

  defp assignment_id!(out) do
    decoded = JSON.decode!(out)
    id = decoded["id"] || get_in(decoded, ["assignment", "id"])
    assert is_binary(id), "no assignment in #{out}"
    id
  end

  defp review!(ctx, reviewer, reviewed),
    do: file!(ctx, reviewer, review_card!(ctx, reviewer, reviewed))

  # Files the verdict as the reviewer and returns the attest's id.
  defp file!(ctx, reviewer, card) do
    args = ["attest", card, "--kind", "verdict", "--verdict", "reviewed-clean", "--note", "Clean"]
    {out, code} = cli(ctx, session_dir(ctx, reviewer), args)
    assert code == 0, "the verdict was refused: #{out}"

    [%{"id" => id}] =
      query(ctx, "SELECT id FROM attests WHERE assignmentId='#{card}' AND kind='verdict'")

    id
  end

  defp complete!(ctx, holder, assignment) do
    {out, code} = complete(ctx, holder, assignment)
    assert code == 0, "completion was refused: #{out}"
    assert state(ctx, assignment) == "closed"
  end

  defp refused!(ctx, holder, assignment) do
    {out, code} = complete(ctx, holder, assignment)
    assert code != 0, "completion was accepted: #{out}"
    assert out =~ @completion_rule, out
    assert state(ctx, assignment) == "open"
  end

  defp complete(ctx, holder, assignment) do
    args = ["attest", assignment, "--kind", "completion", "--note", "Done"]
    cli(ctx, session_dir(ctx, holder), args)
  end

  # The organization commits the example to its own identity.
  defp restart_with_rule!(ctx, rule, while_stopped \\ fn -> :ok end) do
    {:ok, sandbox} =
      Sandbox.restart(ctx.sandbox, fn ->
        identity = Path.join(ctx.base_dir, "identity")
        File.mkdir_p!(Path.join(identity, "rules"))
        relative = "rules/#{rule}.toml"
        File.cp!(Path.join(@examples, "#{rule}.toml"), Path.join(identity, relative))
        git!(identity, ["add", relative])
        git!(identity, ["commit", "-q", "-m", "Add #{rule}", "--", relative])
        while_stopped.()
        :ok
      end)

    %{ctx | sandbox: sandbox, gateway: sandbox.gateway}
  end

  defp git!(dir, args) do
    config = ["-c", "user.name=e2e", "-c", "user.email=e2e@example.invalid"]
    {out, code} = System.cmd("git", config ++ args, cd: dir, stderr_to_stdout: true)
    assert code == 0, out
  end

  # A session's workdir: the CLI finds the session's credential there.
  defp session_dir(ctx, session) do
    [%{"cliToken" => token}] =
      query(ctx, "SELECT cliToken FROM sessions WHERE sessionKey='#{session}'")

    name = :crypto.hash(:sha256, session) |> Base.encode16(case: :lower) |> binary_part(0, 12)
    dir = Path.join([ctx.sandbox.dir, "agents", name])
    File.mkdir_p!(dir)

    File.write!(
      Path.join(dir, ".tightbeam-session"),
      JSON.encode!(%{
        url: "http://127.0.0.1:#{ctx.port}",
        token: token,
        sessionKey: session
      })
    )

    dir
  end

  defp as_user(ctx), do: ["--as-user", ctx.client.user_id]

  defp cli(ctx, dir, args) do
    System.cmd(Path.join(ctx.base_dir, "bin/tightbeam"), args,
      cd: dir,
      stderr_to_stdout: true,
      env: [
        {"HOME", ctx.sandbox.home},
        {"TMPDIR", ctx.sandbox.tmp},
        {"TIGHTBEAM_BASE_DIR", ctx.base_dir}
      ]
    )
  end

  defp write_state!(ctx, sql) do
    {out, code} =
      System.cmd("sqlite3", [Path.join(ctx.base_dir, "state.db"), sql], stderr_to_stdout: true)

    assert code == 0, out
  end

  defp turns(ctx, session) do
    query(
      ctx,
      "SELECT seq, status, harness, provider, error FROM turns WHERE sessionKey='#{session}'"
    )
  end

  defp delivered(ctx, session),
    do: Enum.count(turns(ctx, session), &(&1["status"] == "delivered"))

  defp running?(ctx, session), do: Enum.any?(turns(ctx, session), &(&1["status"] == "running"))

  defp harness(ctx, session), do: session_field(ctx, session, "harness")
  defp provider(ctx, session), do: session_field(ctx, session, "provider")

  defp session_field(ctx, session, field) do
    [row] = query(ctx, "SELECT #{field} FROM sessions WHERE sessionKey='#{session}'")
    row[field]
  end

  defp verdict_provider(ctx, id) do
    [%{"byProvider" => provider}] = query(ctx, "SELECT byProvider FROM attests WHERE id='#{id}'")
    provider
  end

  defp state(ctx, assignment) do
    [%{"state" => state}] = query(ctx, "SELECT state FROM assignments WHERE id='#{assignment}'")
    state
  end

  defp query(ctx, sql), do: Substrate.query(ctx.base_dir, sql)
end
