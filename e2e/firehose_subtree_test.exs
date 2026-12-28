defmodule Tightbeam.E2E.FirehoseSubtreeTest do
  # A change-feed subscription filtered to one session's subtree, opened over
  # the real change websocket against the packaged gateway, receives the
  # root's, a direct child's and a grandchild's events, and those of a
  # descendant spawned after the subscription is ready, without reconnecting.
  #
  # An unrelated session's events and an event with no session at all stay
  # off that subscription. Each exclusion is shown, not assumed: an unfiltered
  # control feed on the same gateway receives the excluded event, and a later
  # in-scope sentinel reaches the filtered feed, so the excluded event had
  # already been fanned out when the filtered feed was checked.
  #
  # Reparenting the direct child outside the subtree takes its branch out of
  # scope on the open subscription; reparenting it back brings it back.
  # Retiring a branch keeps its ancestry: a later change to a work item a
  # retired session created still reaches the subscription.
  #
  # Every event comes from the packaged CLI's production commands.
  use Tightbeam.E2E.Case, area: "streams", harnesses: ["claude"]

  alias Tightbeam.ClientE2E.{SimClient, Substrate}
  alias Tightbeam.E2E.Sandbox

  @wait_ms 30_000

  test "a session-subtree change feed follows its descendants and nothing else", context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0"])
    user = ["--as-user", ctx.client.user_id]
    person = ctx.sandbox.dir

    root = spawn!(ctx, person, "subtree root", user)
    other = spawn!(ctx, person, "unrelated", user)
    child = spawn!(ctx, session_dir(ctx, root), "child", [])
    grandchild = spawn!(ctx, session_dir(ctx, child), "grandchild", [])
    middle = spawn!(ctx, session_dir(ctx, child), "middle", [])
    leaf = spawn!(ctx, session_dir(ctx, middle), "leaf", [])

    # The lineage the filter follows is the one the gateway recorded.
    for {key, parent} <- [{child, root}, {grandchild, child}, {middle, child}, {leaf, middle}] do
      assert parent_of(ctx, key) == parent, "#{key} was not spawned under #{parent}"
    end

    leaf_item =
      cli!(ctx, session_dir(ctx, leaf), ["work-item-create", "--title", "Leaf work"])["id"]

    {:ok, tree} = SimClient.changes(ctx.client, %{"sessionSubtree" => root})
    {:ok, _ready, tree} = SimClient.await(tree, 0, &ready?/1, @wait_ms)
    {:ok, all} = SimClient.changes(ctx.client, %{})
    {:ok, _ready, all} = SimClient.await(all, 0, &ready?/1, @wait_ms)

    # Root, direct child and grandchild each reach the subtree feed.
    feeds = {tree, all}

    feeds =
      Enum.reduce([root, child, grandchild], feeds, fn key, feeds ->
        {feeds, _} = expect_in(feeds, poke(ctx, key, user), "event for #{key}")
        feeds
      end)

    # An unrelated session's event stays off it.
    feeds = expect_out(feeds, ctx, poke(ctx, other, user), root, user, "unrelated session")

    # An event attributable to no session stays off it.
    org_item = cli!(ctx, person, ["work-item-create", "--title", "Org-wide note"] ++ user)["id"]
    feeds = expect_out(feeds, ctx, org_item, root, user, "work item with no session")

    # A descendant spawned after the subscription is ready is in scope: its
    # spawn notice and its later events arrive without reconnecting.
    newbie = spawn!(ctx, session_dir(ctx, grandchild), "late descendant", [])
    {feeds, _} = expect_in(feeds, newbie, "spawn of the late descendant")
    {feeds, _} = expect_in(feeds, poke(ctx, newbie, user), "event for the late descendant")

    # Reparenting the child under the unrelated session moves its branch out.
    reparent!(ctx, child, other, user)

    feeds =
      expect_out(feeds, ctx, poke(ctx, grandchild, user), root, user, "moved-out grandchild")

    feeds =
      expect_out(feeds, ctx, poke(ctx, newbie, user), root, user, "moved-out late descendant")

    # Reparenting it back brings the branch back in.
    reparent!(ctx, child, root, user)
    {feeds, _} = expect_in(feeds, poke(ctx, grandchild, user), "grandchild moved back in")

    # Retiring the middle session retires its leaf too. Both retirements reach
    # the subtree feed, and the leaf keeps its ancestry once retired.
    cli!(ctx, person, ["retire", "--session", middle] ++ user)
    {feeds, _} = expect_in(feeds, &retired?(&1, middle), "retirement of #{middle}")
    {feeds, _} = expect_in(feeds, &retired?(&1, leaf), "retirement of #{leaf}")

    for key <- [middle, leaf] do
      assert [%{"state" => "retired"}] ==
               Substrate.query(
                 ctx.base_dir,
                 "SELECT state FROM sessions WHERE sessionKey='#{key}'"
               )
    end

    cli!(ctx, person, ["work-item-update", leaf_item, "--title", "Leaf work renamed"] ++ user)

    {{tree, all}, _} =
      expect_in(feeds, &(about?(&1, leaf_item) and updated?(&1)), "retired leaf's work item")

    feeds = {tree, all}

    # An operator decision raised by a subtree session, with no assignment,
    # reaches the feed; one raised by the unrelated session does not.
    asks = cli!(ctx, person, ["work-item-create", "--title", "Questions"] ++ user)["id"]
    child_ask = ask!(ctx, child, asks, "Subtree question")
    {feeds, _} = expect_in(feeds, &(decision?(&1) and about?(&1, child_ask)), "child's decision")
    other_ask = ask!(ctx, other, asks, "Unrelated question")

    feeds =
      expect_out(
        feeds,
        ctx,
        &(decision?(&1) and about?(&1, other_ask)),
        root,
        user,
        "unrelated decision"
      )

    # Work shared by the subtree and the unrelated session does not widen the
    # unrelated session's own assignment or turn into the subtree.
    shared = cli!(ctx, person, ["work-item-create", "--title", "Shared work"] ++ user)["id"]
    {feeds, _} = expect_in(feeds, assign!(ctx, root, shared, user), "root's shared assignment")
    other_part = assign!(ctx, other, shared, user)

    feeds =
      expect_out(
        feeds,
        ctx,
        &(assignment?(&1) and about?(&1, other_part)),
        root,
        user,
        "unrelated shared assignment"
      )

    cli!(
      ctx,
      person,
      ["wake", "--session", other, "--assignment", other_part, "--prompt", "Shared turn"] ++ user
    )

    {tree, all} =
      expect_out(
        feeds,
        ctx,
        &turn_ended?(&1, other),
        root,
        user,
        "unrelated turn on shared work",
        180_000
      )

    refute Enum.any?(SimClient.frames(tree), &turn_of?(&1, other)),
           "the subtree feed received a turn event of the unrelated session"

    # Nothing unrelated arrived on the subtree feed at any point. Notices about
    # the shared work item itself legitimately name both sessions.
    tree = SimClient.settle(tree, 1_000)
    refute tree.closed, "the subtree change feed closed"
    assert stray(tree, other, shared, [org_item, other_ask, other_part]) == []

    SimClient.disconnect(tree)
    SimClient.disconnect(all)

    # After a gateway restart the index is rebuilt from the database, and a
    # fresh subtree feed draws the same boundary: the reparented-back branch,
    # the late descendant and the retired leaf's ancestry are in; the
    # unrelated session is out.
    {:ok, sandbox} = Sandbox.restart(ctx.sandbox)
    ctx = %{ctx | gateway: sandbox.gateway, sandbox: sandbox}
    {:ok, tree} = SimClient.changes(ctx.client, %{"sessionSubtree" => root})
    {:ok, _ready, tree} = SimClient.await(tree, 0, &ready?/1, @wait_ms)
    {:ok, all} = SimClient.changes(ctx.client, %{})
    {:ok, _ready, all} = SimClient.await(all, 0, &ready?/1, @wait_ms)
    feeds = {tree, all}

    {feeds, _} = expect_in(feeds, poke(ctx, grandchild, user), "grandchild after restart")
    {feeds, _} = expect_in(feeds, poke(ctx, newbie, user), "late descendant after restart")
    feeds = expect_out(feeds, ctx, poke(ctx, other, user), root, user, "unrelated after restart")

    # Assignments opened before the restart keep their participants.
    attest!(ctx, other, other_part)

    feeds =
      expect_out(
        feeds,
        ctx,
        &(not work_item?(&1) and about?(&1, other_part)),
        root,
        user,
        "unrelated attest on shared work after restart"
      )

    cli!(ctx, person, ["work-item-update", leaf_item, "--title", "Leaf work again"] ++ user)

    {{tree, all}, _} =
      expect_in(
        feeds,
        &(about?(&1, leaf_item) and updated?(&1)),
        "retired leaf's work item after restart"
      )

    tree = SimClient.settle(tree, 1_000)
    assert stray(tree, other, shared, [org_item, other_ask, other_part]) == []

    File.write!(
      Path.join(ctx.sandbox.dir, "firehose-subtree.txt"),
      "root=#{root}\nchild=#{child}\ngrandchild=#{grandchild}\nlate=#{newbie}\n" <>
        "unrelated=#{other}\nretired=#{middle},#{leaf}\n" <>
        "restarted_subtree_frames=#{length(SimClient.frames(tree))}\n" <>
        "restarted_control_frames=#{length(SimClient.frames(all))}\n"
    )

    SimClient.disconnect(tree)
    SimClient.disconnect(all)
    assert_rows(ctx, rows)
  end

  # Waits for a matching event on both feeds. `want` is an id the event must
  # mention, or a predicate.
  defp expect_in({tree, all}, want, label, wait_ms \\ @wait_ms) do
    match = matcher(want)

    assert {:ok, _, all} = SimClient.await(all, 0, match, wait_ms),
           "the control feed did not receive the #{label}"

    assert {:ok, frame, tree} = SimClient.await(tree, 0, match, @wait_ms),
           "the subtree feed did not receive the #{label}"

    {{tree, all}, frame}
  end

  # The control feed receives the excluded event. A sentinel event for the root,
  # sent after it, then reaches the subtree feed; by then the excluded event had
  # been fanned out and must not be on the subtree feed.
  defp expect_out({tree, all}, ctx, excluded, root, user, label, wait_ms \\ @wait_ms) do
    match = matcher(excluded)

    assert {:ok, _, all} = SimClient.await(all, 0, match, wait_ms),
           "the control feed did not receive the #{label} event"

    {{tree, all}, _} = expect_in({tree, all}, poke(ctx, root, user), "sentinel after #{label}")

    leaked = Enum.filter(SimClient.frames(tree), match)
    assert leaked == [], "the subtree feed received the #{label} event: #{inspect(leaked)}"
    {tree, all}
  end

  # One attributable event for a session: an assignment opened for it in a work
  # item of its own, so the event's only session participant is `key`.
  defp poke(ctx, key, user) do
    item = cli!(ctx, ctx.sandbox.dir, ["work-item-create", "--title", "Poke"] ++ user)["id"]
    assign!(ctx, key, item, user)
  end

  defp assign!(ctx, key, item, user) do
    assignment =
      cli!(
        ctx,
        ctx.sandbox.dir,
        ["assign", "--subject", "Part", "--session", key, "--work-item", item] ++ user
      )

    assert assignment["holderKey"] == key
    assignment["id"]
  end

  # An operator decision raised by `key` on a work item, with no assignment.
  defp ask!(ctx, key, item, question) do
    asked =
      cli!(ctx, session_dir(ctx, key), [
        "operator-ask",
        "--question",
        question,
        "--work-item",
        item
      ])

    id = asked["id"] || asked["decisionRequestId"] || get_in(asked, ["decisionRequest", "id"])
    assert is_binary(id), "operator-ask: #{inspect(asked)}"
    id
  end

  defp attest!(ctx, key, assignment) do
    cli!(ctx, session_dir(ctx, key), [
      "attest",
      assignment,
      "--kind",
      "progress",
      "--note",
      "Still going"
    ])
  end

  # Frames on the subtree feed whose subject is the unrelated session, or that
  # name it or an excluded id. A subtree session's own notice may name the
  # unrelated session as a former parent, and notices about the shared work
  # item name both; those are checked by their own assertions.
  defp stray(tree, other, shared, excluded) do
    Enum.filter(SimClient.frames(tree), fn frame ->
      subject = get_in(frame, ["refs", "sessionKey"])

      subject == other or
        (not String.starts_with?(class(frame), "session.") and not about?(frame, shared) and
           (about?(frame, other) or Enum.any?(excluded, &about?(frame, &1))))
    end)
  end

  defp reparent!(ctx, key, parent, user) do
    cli!(
      ctx,
      ctx.sandbox.dir,
      ["session-reparent", "--session", key, "--parent", parent, "--key", unique("reparent")] ++
        user
    )

    assert parent_of(ctx, key) == parent, "#{key} was not reparented to #{parent}"
  end

  defp parent_of(ctx, key) do
    [%{"parent" => parent}] =
      Substrate.query(
        ctx.base_dir,
        "SELECT #{Tightbeam.Org.current_parent_sql("sessions")} AS parent FROM sessions " <>
          "WHERE sessionKey='#{key}'"
      )

    parent
  end

  defp matcher(want) when is_function(want, 1), do: want
  defp matcher(id) when is_binary(id), do: &about?(&1, id)

  defp class(frame), do: frame["class"] || ""

  defp ready?(frame), do: frame["type"] == "subscription_ready"

  defp about?(frame, id),
    do: is_binary(frame["class"]) and String.contains?(JSON.encode!(frame), id)

  defp decision?(frame), do: String.starts_with?(class(frame), "decision_request.")
  defp work_item?(frame), do: String.starts_with?(class(frame), "work_item.")
  defp assignment?(frame), do: String.starts_with?(class(frame), "assignment.")

  defp turn_of?(frame, key),
    do:
      String.starts_with?(class(frame), "turn.") and
        get_in(frame, ["refs", "sessionKey"]) == key

  defp turn_ended?(frame, key), do: frame["class"] == "turn.ended" and turn_of?(frame, key)

  defp updated?(frame), do: String.starts_with?(class(frame), "work_item.")

  defp retired?(frame, key),
    do: frame["class"] == "session.retired" and get_in(frame, ["refs", "sessionKey"]) == key

  defp unique(prefix), do: "e2e-subtree-#{prefix}-#{System.unique_integer([:positive])}"

  defp spawn!(ctx, dir, name, caller) do
    spawned =
      cli!(
        ctx,
        dir,
        ["spawn", "--display", "E2E #{name}", "--harness", ctx.leg.harness] ++ caller
      )

    key = spawned["sessionKey"] || get_in(spawned, ["session", "sessionKey"])
    assert is_binary(key), "spawn #{name}: #{inspect(spawned)}"
    key
  end

  # A session's workdir: the CLI finds the session's credential there.
  defp session_dir(ctx, session) do
    [%{"cliToken" => token}] =
      Substrate.query(
        ctx.base_dir,
        "SELECT cliToken FROM sessions WHERE sessionKey='#{session}'"
      )

    name = :crypto.hash(:sha256, session) |> Base.encode16(case: :lower) |> binary_part(0, 12)
    dir = Path.join([ctx.sandbox.dir, "agents", name])
    File.mkdir_p!(dir)

    File.write!(
      Path.join(dir, ".tightbeam-session"),
      JSON.encode!(%{url: "http://127.0.0.1:#{ctx.port}", token: token, sessionKey: session})
    )

    dir
  end

  defp cli!(ctx, dir, args) do
    {out, code} =
      System.cmd(Path.join(ctx.base_dir, "bin/tightbeam"), args,
        cd: dir,
        env: [
          {"HOME", ctx.sandbox.home},
          {"TMPDIR", ctx.sandbox.tmp},
          {"TIGHTBEAM_BASE_DIR", ctx.base_dir}
        ]
      )

    assert code == 0, "tightbeam #{Enum.join(args, " ")} exited #{code}: #{out}"
    JSON.decode!(out)
  end
end
