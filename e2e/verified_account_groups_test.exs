defmodule Tightbeam.E2E.VerifiedAccountGroupsTest do
  # One card per actual provider account, not per machine: an integration reads
  # which registrations are the same account, on any machine and under its
  # default or a named login, and which are not yet known to be.
  #
  # The gateway runs beside a second machine behind its own sshd (the satellite).
  # Every Codex login is signed in through the packaged `tightbeam onboard`, on
  # the machine it belongs to. A Codex credential names a workspace, not an
  # account, so no sign-in here is provider proof of membership: every login
  # stays unresolved until an administrator confirms which logins are one
  # account. The accounts are the scripted server's: `e2e-account` and
  # `e2e-second`, whose usage reads the same, and logins whose credential names
  # no workspace at all. Usage is tracked per allowance: moving one login to
  # another allowance gives it a new revision and keeps its ordinary reading.
  # A Codex usage read is no proof of an allowance, so the integration's native
  # capacity read never gives one; a proven native reading is staged in the
  # disposable state while the gateway is stopped.
  use Tightbeam.E2E.Case, area: "verified-account-groups", harnesses: ["codex"]

  import Tightbeam.E2E.Accounts,
    only: [
      add_second!: 1,
      choose_sign_in!: 2,
      cli!: 2,
      cli!: 3,
      onboard!: 2,
      script!: 2,
      script!: 4,
      second: 0,
      shared: 0,
      sign_in_shared!: 1
    ]

  alias Tightbeam.ClientE2E.{SimClient, Substrate}
  alias Tightbeam.E2E
  alias Tightbeam.E2E.{Sandbox, Satellite}

  @moduletag timeout: 20 * 60_000
  @moduletag stands_in: "the Codex browser sign-in and OpenAI's account and usage endpoints"

  @groups "/api/accounts/verified-groups"
  @verification "/api/accounts/verification"

  test "an account signed in on several machines and logins reads as one verified group",
       context do
    {ctx, rows, satellite} = start_with_satellite!(context)
    here = E2E.machine()
    user = ctx.client.user_id

    # The machine's default login was found on disk, not signed in through
    # Tightbeam: it is unresolved, with no group, and no count is claimed.
    here_default = account_id!(ctx, here, "shared")
    snapshot = groups!(ctx)
    assert snapshot["groups"] == []
    assert here_default in snapshot["unverifiedRegistrationIds"]
    assert snapshot["membershipComplete"] == false

    # With no sign-in observed for it, the operator vouches for the login that
    # is registered now by echoing its explicit null signedInAt. Leaving the
    # field out is not the same claim and is refused.
    assert %{"signedInAt" => nil} = account!(ctx, here_default)
    found = fn -> [%{"registrationId" => here_default, "signedInAt" => nil}] end

    assert {400, _} =
             post(ctx, %{
               "action" => "confirm",
               "confirmation" => "standalone",
               "members" => [%{"registrationId" => here_default}]
             })

    null_baseline = confirm!(ctx, standalone_members(found.()))

    assert %{"evidence" => ["operator_verified"], "registrationIds" => [^here_default]} =
             group_of!(groups!(ctx), here_default)

    # Withdrawn, it is unresolved again.
    assert {200, _} = post(ctx, withdrawal(null_baseline))
    assert groups!(ctx) == snapshot

    # Confirmed again, then signed in through Tightbeam: the managed
    # replacement ends the null-baseline confirmation (asserted below).
    _replaced_baseline = confirm!(ctx, standalone_members(found.()))
    assert group_of!(groups!(ctx), here_default)["evidence"] == ["operator_verified"]

    # e2e-account: the default login here, signed in again, and a named login on
    # the satellite. e2e-second: a named login here and the satellite's default.
    onboard!(ctx, shared())
    add_second!(ctx)
    here_named = new_account!(ctx, [here_default], here)

    cli!(
      ctx,
      ["assimilate", "satellite", "--name", "satellite", "--base-dir", satellite.base] ++
        ["--harness", "codex"],
      [{"PATH", satellite.bin <> ":" <> System.get_env("PATH")}]
    )

    choose_sign_in!(ctx, second())
    Satellite.cli!(satellite, user, ["onboard", "openai"])
    there_default = account_id!(ctx, "satellite", "shared")

    choose_sign_in!(ctx, shared())
    Satellite.cli!(satellite, user, ["onboard", "openai", "--account", "new", "--label", "Work"])
    there_named = new_account!(ctx, [there_default], "satellite")

    # Each pair shares a workspace, which is not proof of one account: all four
    # logins are unresolved, including the found default, whose null-baseline
    # confirmation the managed sign-in ended.
    aliases = [here_default, there_named, here_named, there_default]
    snapshot = groups!(ctx)
    assert snapshot["groups"] == []
    assert Enum.all?(aliases, &(&1 in snapshot["unverifiedRegistrationIds"]))
    assert snapshot["membershipComplete"] == false

    # A shared workspace and equal usage do not make one account: two logins
    # in e2e-account's workspace, confirmed as separate people, read as two
    # groups, whatever their readings.
    assert readings!(ctx, here_default) == readings!(ctx, here_named)
    confirm!(ctx, confirmation(ctx, "standalone", [here_default]))
    confirm!(ctx, confirmation(ctx, "standalone", [there_named]))
    snapshot = groups!(ctx)
    apart = [group_of!(snapshot, here_default), group_of!(snapshot, there_named)]
    assert Enum.map(apart, & &1["registrationIds"]) == [[here_default], [there_named]]
    assert Enum.all?(apart, &(&1["evidence"] == ["operator_verified"]))
    assert hd(apart)["id"] != List.last(apart)["id"]

    # The administrator then confirms each account's default and named logins
    # across the two machines, which replaces both standalone confirmations.
    # The two accounts read the same usage and stay two.
    confirm!(ctx, confirmation(ctx, "same_account", [here_default, there_named]))
    confirm!(ctx, confirmation(ctx, "same_account", [here_named, there_default]))
    snapshot = groups!(ctx)
    first = group_of!(snapshot, here_default)
    other = group_of!(snapshot, here_named)
    assert first["registrationIds"] == Enum.sort([here_default, there_named])
    assert other["registrationIds"] == Enum.sort([here_named, there_default])
    assert first["evidence"] == ["operator_verified"]
    assert other["evidence"] == ["operator_verified"]
    assert first["id"] != other["id"]
    refute Enum.any?(aliases, &(&1 in snapshot["unverifiedRegistrationIds"]))
    assert_one_group_each!(snapshot)
    assert_no_identity!(ctx, snapshot)

    # Binding e2e-second's named login for the first time leaves its ordinary
    # usage read above in place, and gives no native sample: membership is no
    # proof of which allowance a reading measured.
    assert used(unbound_sample!(ordinary_cache!(ctx), here_named)) == [1]
    suppressed!(native_cache!(ctx), here_named)

    # A login whose credential names no workspace stays unresolved on either
    # machine, and the snapshot says membership is incomplete.
    choose_unidentified_sign_in!(ctx, "e2e-unlinked")
    before = ids(ctx)

    cli!(ctx, ["onboard", "openai", "--account", "new", "--label", "Unlinked"], [
      {"PATH", sign_in_path(ctx)}
    ])

    here_unlinked = new_account!(ctx, before, here)
    choose_unidentified_sign_in!(ctx, "e2e-unlinked")
    before = ids(ctx)

    Satellite.cli!(satellite, user, [
      "onboard",
      "openai",
      "--account",
      "new",
      "--label",
      "Unlinked"
    ])

    there_unlinked = new_account!(ctx, before, "satellite")
    snapshot = groups!(ctx)
    assert here_unlinked in snapshot["unverifiedRegistrationIds"]
    assert there_unlinked in snapshot["unverifiedRegistrationIds"]
    refute Enum.any?(snapshot["groups"], &(here_unlinked in &1["registrationIds"]))
    refute Enum.any?(snapshot["groups"], &(there_unlinked in &1["registrationIds"]))
    assert snapshot["membershipComplete"] == false

    # The integration's own invocation, from a clean working directory under its
    # process name: the CLI read is the same snapshot, and the opt-in watch
    # prints one capacity snapshot line once it is subscribed.
    assert integration_groups!(ctx) == snapshot
    watch = start_watch!(ctx)
    suppressed!(next_line!(watch), here_named)

    # A second watch reaches the same gateway through a relay that withholds
    # every capacity.changed frame (e2e/support/firehose_class_filter.py), so a
    # line it prints after subscribing can only come from a membership
    # invalidation, and the relay's connection count shows it did not
    # reconnect to print it.
    filtered = start_filtered_watch!(ctx)
    assert %{"results" => _} = next_line!(filtered)

    # Usage is tracked per allowance. e2e-second's named login here stays
    # registered and signed in, unchanged, while the administrator moves it to
    # an allowance metered on its own and then back. Each binding has its own
    # allowanceRevision in the snapshot, and an integration joins a capacity
    # sample to membership only when the sample carries that revision. A Codex
    # usage read observes a workspace, not an allowance, so no read here is
    # proof of one: the ordinary cache read keeps it across moves, and the
    # integration's native read and watch never give it.
    moved = here_named
    signed_in_at = account!(ctx, moved)["signedInAt"]

    # Two more watches behind relays that also withhold capacity.changed: one
    # sees the next membership invalidation arrive after a missing sequence
    # number, the other sees reload_required in its place. Each must reconnect
    # and read afresh to print anything.
    gap = start_filtered_watch!(ctx, ["accounts.verified_groups.changed", "gap"])
    reload = start_filtered_watch!(ctx, ["accounts.verified_groups.changed", "reload"])
    for w <- [gap, reload], do: assert(%{"results" => _} = next_line!(w))

    # A successful read under the first binding: ordinary, not native.
    usage!(ctx, %{"used_percent" => %{second() => 30}})
    first_revision = revision!(ctx, moved)
    assert [%{"usedPercent" => 30}] = readings!(ctx, moved)
    assert used(unbound_sample!(ordinary_cache!(ctx), moved)) == [30]
    suppressed!(native_cache!(ctx), moved)
    assert revision!(ctx, moved) == first_revision

    # A read starts under the first binding and is still in flight when the
    # administrator moves the login; OpenAI's usage reads fail from then on.
    entered = Path.join(ctx.sandbox.dir, "allowance-read-entered")
    release = Path.join(ctx.sandbox.dir, "allowance-read-release")
    barrier = %{"account" => second(), "entered" => entered, "release" => release}
    usage!(ctx, %{"used_percent" => %{second() => 77}, "usage_barrier" => barrier})

    late =
      Task.async(fn -> SimClient.get(ctx.client, "/api/capacity/#{moved}", refresh: "wait") end)

    await_file!(entered)
    Enum.each([filtered, gap, reload], &flush_lines/1)
    confirm!(ctx, confirmation(ctx, "standalone", [moved]))
    usage!(ctx, %{"usage_unavailable" => [second()]})
    File.write!(release, "")

    # The late answer was collected under the earlier binding and is refused:
    # the read reports the change and gives the reading from before it.
    assert {200, %{"status" => "stale", "error" => %{"code" => "CREDENTIAL_CHANGED"}} = refused} =
             Task.await(late, 30_000)

    assert used(unbound_sample!(%{"results" => [refused]}, moved)) == [30]

    # The ordinary read keeps the reading from before the move, not the refused
    # answer. The membership-only line, the fresh reads after the gap and after
    # reload_required, a fresh watch and the direct native read give the moved
    # login no sample and no plan or usage time.
    assert used(unbound_sample!(ordinary_cache!(ctx), moved)) == [30]
    suppressed!(next_line!(filtered), moved)
    assert_one_connection!(filtered)

    for w <- [gap, reload] do
      suppressed!(next_line!(w), moved)
      assert %{"websockets" => 2, "disrupted" => 1} = stats!(w)
      stop_watch(w)
    end

    suppressed!(native_cache!(ctx), moved)
    fresh = start_watch!(ctx)
    suppressed!(next_line!(fresh), moved)
    stop_watch(fresh)

    # The registration is the same one, now its own group under a new revision.
    snapshot = groups!(ctx)
    assert account!(ctx, moved)["signedInAt"] == signed_in_at
    assert group_of!(snapshot, moved)["registrationIds"] == [moved]
    assert there_default in snapshot["unverifiedRegistrationIds"]
    second_revision = revision!(ctx, moved)
    refute second_revision == first_revision

    # A failed read under the new binding gives the native read nothing; the
    # ordinary read keeps its last reading.
    assert {200, %{"status" => "stale", "error" => %{"code" => "UPSTREAM_UNAVAILABLE"}}} =
             SimClient.get(ctx.client, "/api/capacity/#{moved}", refresh: "wait")

    assert used(unbound_sample!(ordinary_cache!(ctx), moved)) == [30]
    suppressed!(native_cache!(ctx), moved)

    # A successful read under the new binding is ordinary usage only, and
    # reads leave the revision as it was.
    usage!(ctx, %{"used_percent" => %{second() => 64}})
    assert [%{"usedPercent" => 64}] = readings!(ctx, moved)
    assert used(unbound_sample!(ordinary_cache!(ctx), moved)) == [64]
    suppressed!(native_cache!(ctx), moved)
    assert revision!(ctx, moved) == second_revision

    # Moving back to the allowance shared with the satellite's default login is
    # another change: a third revision, still no native sample, and the
    # ordinary reading kept.
    back =
      lines_after!([filtered], fn ->
        confirm!(ctx, confirmation(ctx, "same_account", [moved, there_default]))
      end)

    suppressed!(hd(back), moved)
    assert_one_connection!(filtered)
    snapshot = groups!(ctx)
    assert group_of!(snapshot, moved)["registrationIds"] == Enum.sort([moved, there_default])
    third_revision = revision!(ctx, moved)
    refute third_revision in [first_revision, second_revision]
    assert used(unbound_sample!(ordinary_cache!(ctx), moved)) == [64]
    suppressed!(native_cache!(ctx), moved)

    usage!(ctx, %{"used_percent" => %{second() => 48}})
    assert [%{"usedPercent" => 48}] = readings!(ctx, moved)
    assert used(unbound_sample!(ordinary_cache!(ctx), moved)) == [48]
    suppressed!(native_cache!(ctx), moved)
    alias_groups = groups!(ctx)["groups"]

    # Only an administrator's own credential may claim a human verification:
    # not another user's, not an agent session's.
    unlinked = [here_unlinked, there_unlinked]
    cli!(ctx, ["add-user", "sam"])
    same = confirmation(ctx, "same_account", unlinked)

    assert {403, _} =
             SimClient.post_json_as(
               ctx.client,
               ctx.client.cli_token,
               @verification <> "?asUser=sam",
               same
             )

    assert {403, _} =
             SimClient.post_json_as(ctx.client, session_token!(ctx), @verification, same)

    assert groups!(ctx)["groups"] == alias_groups

    # The operator confirms the two unidentified logins are one account.
    # A membership-only change, with no usage change, still prints a line, and
    # the membership read after it shows the change.
    first_confirmation = on_line!([watch, filtered], fn -> confirm!(ctx, same) end)
    assert_one_connection!(filtered)
    snapshot = integration_groups!(ctx)
    assert snapshot == groups!(ctx)

    assert %{"evidence" => ["operator_verified"], "registrationIds" => members} =
             group_of!(snapshot, here_unlinked)

    assert members == Enum.sort(unlinked)
    refute Enum.any?(unlinked, &(&1 in snapshot["unverifiedRegistrationIds"]))

    # A confirmation names the logins it saw; a stale one changes nothing.
    stale = update_in(same, ["members"], &Enum.map(&1, fn m -> %{m | "signedInAt" => 1} end))
    assert {409, _} = post(ctx, stale)

    assert groups!(ctx)["groups"] == snapshot["groups"]

    # Correction: a standalone confirmation replaces the whole earlier one.
    standalone =
      on_line!([watch, filtered], fn ->
        confirm!(ctx, confirmation(ctx, "standalone", [here_unlinked]))
      end)

    assert_one_connection!(filtered)

    snapshot = integration_groups!(ctx)

    assert %{"evidence" => ["operator_verified"], "registrationIds" => [^here_unlinked]} =
             group_of!(snapshot, here_unlinked)

    assert there_unlinked in snapshot["unverifiedRegistrationIds"]
    assert {409, _} = post(ctx, withdrawal(first_confirmation))

    # Withdrawal: the account goes back to unresolved.
    on_line!([watch, filtered], fn -> assert({200, _} = post(ctx, withdrawal(standalone))) end)
    assert_one_connection!(filtered)
    stop_watch(filtered)
    snapshot = integration_groups!(ctx)
    assert Enum.all?(unlinked, &(&1 in snapshot["unverifiedRegistrationIds"]))
    assert snapshot["groups"] == alias_groups

    # Replacing a login's current sign-in ends what was confirmed about it.
    held = confirmation(ctx, "same_account", unlinked)
    _replaced = confirm!(ctx, held)
    choose_unidentified_sign_in!(ctx, "e2e-unlinked")

    on_line!(watch, fn ->
      cli!(ctx, ["onboard", "openai", "--account", here_unlinked], [{"PATH", sign_in_path(ctx)}])
    end)

    snapshot = integration_groups!(ctx)
    assert Enum.all?(unlinked, &(&1 in snapshot["unverifiedRegistrationIds"]))
    assert snapshot["groups"] == alias_groups
    assert {409, _} = post(ctx, held)

    # Removing a confirmed login ends the confirmation for every member, and
    # the removed registration leaves the snapshot.
    confirm!(ctx, confirmation(ctx, "same_account", unlinked))
    on_line!(watch, fn -> cli!(ctx, ["accounts", "remove", there_unlinked]) end)
    snapshot = integration_groups!(ctx)
    refute there_unlinked in snapshot["unverifiedRegistrationIds"]
    refute Enum.any?(snapshot["groups"], &(there_unlinked in &1["registrationIds"]))
    assert here_unlinked in snapshot["unverifiedRegistrationIds"]
    assert snapshot["groups"] == alias_groups

    # Confirm the remaining login as its own account, then read it all back
    # across a gateway restart and a fresh client connection.
    confirm!(ctx, confirmation(ctx, "standalone", [here_unlinked]))
    before_restart = groups!(ctx)
    assert_one_group_each!(before_restart)
    assert_no_identity!(ctx, before_restart)

    flush_lines(watch)
    # While the gateway is stopped, a metered API-key registration is stored
    # as an earlier sign-in left one. It has no usage windows to join and is
    # not a subscription login, so it neither appears nor makes membership
    # incomplete. The moved login's stored ordinary reading is stamped with its
    # current revision, as an earlier build stamped every read under a binding.
    # And since no adapter yet proves which allowance a reading measured, the
    # disposable state is given the native proof such a reading would leave,
    # at a usage (20) no read produced. Whether the collector qualifies a
    # reading is the route tests' to show; this shows what the integration's
    # native read and watch do with one.
    {:ok, sandbox} =
      Sandbox.restart(ctx.sandbox, fn ->
        store_api_key_registration!(ctx, here_named)
        stamp_stored_sample!(ctx, moved, third_revision)
        store_native_proof!(ctx, moved, 20)
      end)

    {:ok, client} = ctx.client |> SimClient.disconnect() |> SimClient.reconnect()
    ctx = %{ctx | sandbox: sandbox, gateway: sandbox.gateway, client: client}
    assert %{"kind" => "api_key"} = account!(ctx, @metered)
    assert groups!(ctx) == before_restart

    # The ordinary read gives the stamped reading; the native read gives only
    # the proof, under the revision the membership read names.
    assert %{"sample" => %{"allowanceRevision" => ^third_revision} = legacy} =
             result_for!(ordinary_cache!(ctx), moved)

    assert used(legacy) == [48]
    assert used(bound_sample!(native_cache!(ctx), moved, third_revision)) == [20]

    # The watch reconnects by itself and prints a fresh snapshot with the proof
    # (no line before the restart carried a native sample), and the membership
    # read after it is unchanged.
    proven = line_until!(watch, &bound?(&1, moved, third_revision))
    assert used(result_for!(proven, moved)["sample"]) == [20]
    assert integration_groups!(ctx) == before_restart

    # A newer read with no allowance proof changes the ordinary read only.
    usage!(ctx, %{"used_percent" => %{second() => 55}})
    flush_lines(watch)
    assert [%{"usedPercent" => 55}] = readings!(ctx, moved)
    assert used(unbound_sample!(ordinary_cache!(ctx), moved)) == [55]
    assert used(bound_sample!(native_cache!(ctx), moved, third_revision)) == [20]
    assert used(bound_sample!(next_line!(watch), moved, third_revision)) == [20]

    # Moving the login again clears the proof from the native read and watch,
    # keeps the ordinary reading, and the line printed with the proof carries
    # a revision the membership read no longer names.
    confirm!(ctx, confirmation(ctx, "standalone", [moved]))
    line_until!(watch, &suppressed?(&1, moved))
    suppressed!(native_cache!(ctx), moved)
    assert used(unbound_sample!(ordinary_cache!(ctx), moved)) == [55]
    fourth_revision = revision!(ctx, moved)
    refute fourth_revision in [first_revision, second_revision, third_revision]
    refute sample_revision(proven, moved) == fourth_revision
    stop_watch(watch)

    assert_rows(ctx, rows)
  end

  # The scripted network sandbox on Linux has only a loopback of its own, out of
  # the satellite sshd's reach, so this gateway runs beside its scripted model
  # server without it, as the archetype-sandbox satellite test does.
  defp start_with_satellite!(context) do
    ctx =
      journey_ctx(
        context,
        fn ctx ->
          {[{"PATH", path}], env} =
            ctx |> sign_in_shared!() |> Enum.split_with(&match?({"PATH", _}, &1))

          satellite = Satellite.start!(path |> String.split(":") |> hd())
          send(self(), {:satellite, satellite})
          env ++ [{"PATH", satellite.bin <> ":" <> path}]
        end,
        source_opts()
      )

    assert_received {:satellite, satellite}
    {ctx, rows} = walk(ctx, ["J0"])
    script!(ctx, [])
    {ctx, rows, satellite}
  end

  defp source_opts do
    if :os.type() == {:unix, :darwin},
      do: [],
      else: [scripted: %{E2E.config().scripted | netns: false}]
  end

  defp groups!(ctx) do
    assert {200, %{"groups" => _, "unverifiedRegistrationIds" => _} = body} =
             SimClient.get(ctx.client, @groups)

    assert is_boolean(body["membershipComplete"])
    assert body["membershipComplete"] == (body["unverifiedRegistrationIds"] == [])
    body
  end

  defp group_of!(snapshot, id) do
    assert [group] = Enum.filter(snapshot["groups"], &(id in &1["registrationIds"])),
           "#{id} is in no single group: #{inspect(snapshot)}"

    group
  end

  # A registration is in one group or unresolved, never both, never twice.
  defp assert_one_group_each!(snapshot) do
    grouped = Enum.flat_map(snapshot["groups"], & &1["registrationIds"])
    assert grouped == Enum.uniq(grouped)

    assert MapSet.disjoint?(
             MapSet.new(grouped),
             MapSet.new(snapshot["unverifiedRegistrationIds"])
           )
  end

  # Group IDs are opaque: neither an account name nor its identity hash appears.
  defp assert_no_identity!(ctx, snapshot) do
    text = JSON.encode!(snapshot)
    refute text =~ shared()
    refute text =~ second()
    refute text =~ "e2e-unlinked"

    for %{"identityKey" => key} when is_binary(key) <-
          Substrate.query(ctx.base_dir, "SELECT identityKey FROM provider_accounts") do
      refute text =~ key
    end
  end

  defp readings!(ctx, id) do
    assert {200, %{"sample" => %{"windows" => windows}}} =
             SimClient.get(ctx.client, "/api/capacity/#{id}", refresh: "wait")

    assert windows != []
    windows |> Enum.map(&Map.take(&1, ["usedPercent", "windowSeconds"])) |> Enum.sort()
  end

  # Rescripts OpenAI's usage answers (e2e/fake_model/fake_model.py).
  defp usage!(ctx, extra), do: script!(ctx, [], [], extra)

  defp revision!(ctx, id) do
    assert %{^id => revision} = groups!(ctx)["allowanceRevisions"]
    assert is_binary(revision)
    revision
  end

  # The integration's native cache read, as its watch makes it, and the
  # ordinary cache read.
  defp native_cache!(ctx) do
    assert {200, %{"results" => _} = body} =
             SimClient.get(ctx.client, "/api/capacity",
               refresh: "cache",
               verifiedAllowance: "true"
             )

    body
  end

  defp ordinary_cache!(ctx) do
    assert {200, %{"results" => _} = body} =
             SimClient.get(ctx.client, "/api/capacity", refresh: "cache")

    body
  end

  defp result_for!(body, id) do
    assert [result] = Enum.filter(body["results"], &(&1["accountId"] == id)),
           "no single capacity result for #{id}: #{inspect(body)}"

    result
  end

  defp sample_revision(body, id),
    do: get_in(result_for!(body, id), ["sample", "allowanceRevision"])

  defp bound?(body, id, revision), do: sample_revision(body, id) == revision

  defp bound_sample!(body, id, revision) do
    assert %{"sample" => %{"allowanceRevision" => ^revision, "windows" => [_ | _]} = sample} =
             result_for!(body, id)

    sample
  end

  # Usage from a read that is no proof of an allowance: it carries no revision.
  defp unbound_sample!(body, id) do
    assert %{"sample" => %{"windows" => [_ | _]} = sample} = result_for!(body, id)
    refute Map.has_key?(sample, "allowanceRevision")
    sample
  end

  # No usage from another allowance: no sample, and no plan or observation
  # time kept in the summary.
  defp suppressed?(body, id) do
    match?(
      %{
        "sample" => nil,
        "summary" => %{"plan" => nil, "usageObservedAt" => nil, "subscriptionObservedAt" => nil}
      },
      result_for!(body, id)
    )
  end

  defp suppressed!(body, id),
    do:
      assert(
        suppressed?(body, id),
        "#{id} still carries usage: #{inspect(result_for!(body, id))}"
      )

  defp used(sample), do: Enum.map(sample["windows"], & &1["usedPercent"])

  defp codex_accounts(ctx) do
    assert {200, %{"accounts" => accounts}} = SimClient.get(ctx.client, "/api/accounts")
    Enum.filter(accounts, &(&1["harness"] == "codex"))
  end

  defp ids(ctx), do: Enum.map(codex_accounts(ctx), & &1["id"])

  defp account_id!(ctx, host, slot) do
    assert [%{"id" => id}] =
             Enum.filter(codex_accounts(ctx), &(&1["host"] == host and &1["slot"] == slot))

    id
  end

  defp new_account!(ctx, before, host) do
    assert [%{"id" => id, "loginState" => "signed_in"}] =
             Enum.filter(codex_accounts(ctx), &(&1["host"] == host and &1["id"] not in before))

    id
  end

  defp confirmation(ctx, kind, ids) do
    accounts = Map.new(codex_accounts(ctx), &{&1["id"], &1})

    %{
      "action" => "confirm",
      "confirmation" => kind,
      "members" =>
        Enum.map(ids, fn id ->
          assert %{"loginState" => "signed_in", "signedInAt" => at} = accounts[id]
          %{"registrationId" => id, "signedInAt" => at}
        end)
    }
  end

  @metered "acct_e2e_metered"

  defp account!(ctx, id) do
    assert [account] = Enum.filter(codex_accounts(ctx), &(&1["id"] == id))
    account
  end

  # The stored ordinary reading as a build that stamped every read under a
  # binding left it.
  defp stamp_stored_sample!(ctx, id, revision) do
    sql = """
    UPDATE capacity_observations
    SET sample = json_set(sample, '$.allowance_revision', '#{revision}')
    WHERE accountId = '#{id}' AND sample IS NOT NULL
      AND json_extract(sample, '$.allowance_revision') IS NULL;
    SELECT changes();
    """

    {out, status} =
      System.cmd("sqlite3", [Path.join(ctx.base_dir, "state.db"), sql], stderr_to_stdout: true)

    assert status == 0, out
    assert String.trim(out) == "1", out
    :ok
  end

  # The native proof of the registration's current binding, as a reading
  # carrying allowance evidence would leave it: its stored reading at `used`.
  defp store_native_proof!(ctx, id, used) do
    sql = """
    UPDATE account_allowance_bindings
    SET sample = (
      SELECT json_set(o.sample,
        '$.allowance_revision', account_allowance_bindings.revision,
        '$.windows[0].used_percent', #{used})
      FROM capacity_observations o WHERE o.accountId = account_allowance_bindings.accountId
    )
    WHERE accountId = '#{id}' AND groupId IS NOT NULL;
    SELECT changes();
    """

    {out, status} =
      System.cmd("sqlite3", [Path.join(ctx.base_dir, "state.db"), sql], stderr_to_stdout: true)

    assert status == 0, out
    assert String.trim(out) == "1", out
    :ok
  end

  defp store_api_key_registration!(ctx, like) do
    sql = """
    INSERT INTO provider_accounts
      (id, host, provider, harness, label, kind, slot, loginState, loginReason,
       identityKey, identityReason, enabled, signedInAt, updatedAt, rowVersion)
    SELECT '#{@metered}', host, provider, harness, 'Metered', 'api_key', '#{@metered}',
           'signed_in', loginReason, NULL, 'not_exposed_by_provider', enabled,
           updatedAt, updatedAt, rowVersion
    FROM provider_accounts WHERE id='#{like}'
    """

    {out, status} =
      System.cmd("sqlite3", [Path.join(ctx.base_dir, "state.db"), sql], stderr_to_stdout: true)

    assert status == 0, out
    :ok
  end

  @process "e2e-account-readings"
  @line_wait_ms 90_000

  # The integration server's invocation: the packaged CLI, the gateway
  # credential it discovers, its process name, and an empty working directory.
  defp integration_env(ctx) do
    dir = Path.join(ctx.sandbox.dir, "integration-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)

    {dir,
     [
       {"HOME", ctx.sandbox.home},
       {"TMPDIR", ctx.sandbox.tmp},
       {"TIGHTBEAM_BASE_DIR", ctx.base_dir}
     ]}
  end

  defp integration_groups!(ctx) do
    {dir, env} = integration_env(ctx)

    {out, code} =
      System.cmd(
        Path.join(ctx.base_dir, "bin/tightbeam"),
        ["accounts", "verified-groups", "--json", "--as-process", @process],
        cd: dir,
        env: env
      )

    assert code == 0, "accounts verified-groups exited #{code}: #{out}"
    assert %{"groups" => _, "unverifiedRegistrationIds" => _} = body = JSON.decode!(out)
    body
  end

  defp start_watch!(ctx, explicit \\ []) do
    {dir, env} = integration_env(ctx)

    env =
      if explicit == [], do: env, else: List.keydelete(env, "TIGHTBEAM_BASE_DIR", 0) ++ explicit

    port =
      Port.open({:spawn_executable, Path.join(ctx.base_dir, "bin/tightbeam")}, [
        :binary,
        :exit_status,
        {:line, 16_777_216},
        args:
          ["capacity", "watch", "--json", "--include-membership-changes"] ++
            ["--as-process", @process],
        cd: dir,
        env: Enum.map(env, fn {k, v} -> {String.to_charlist(k), String.to_charlist(v)} end)
      ])

    {:os_pid, pid} = Port.info(port, :os_pid)
    on_exit(fn -> System.cmd("kill", [Integer.to_string(pid)], stderr_to_stdout: true) end)
    %{port: port, pid: pid}
  end

  # The next complete NDJSON line the watch prints.
  defp next_line!(%{port: port}, partial \\ "") do
    receive do
      {^port, {:data, {:eol, line}}} -> JSON.decode!(partial <> line)
      {^port, {:data, {:noeol, chunk}}} -> next_line!(%{port: port}, partial <> chunk)
      {^port, {:exit_status, code}} -> flunk("capacity watch exited #{code}")
    after
      @line_wait_ms -> flunk("capacity watch printed no line in #{@line_wait_ms} ms")
    end
  end

  defp flush_lines(%{port: port} = watch) do
    receive do
      {^port, {:data, _}} -> flush_lines(watch)
    after
      0 -> :ok
    end
  end

  # The first line the watch prints that satisfies `check`; lines from other
  # changes may come first.
  defp line_until!(watch, check, left \\ 20) do
    line = next_line!(watch)

    cond do
      check.(line) -> line
      left > 1 -> line_until!(watch, check, left - 1)
      true -> flunk("capacity watch printed no matching line: #{inspect(line)}")
    end
  end

  # Runs `change`, then returns the line each watch prints after it.
  defp lines_after!(watches, change) do
    Enum.each(watches, &flush_lines/1)
    change.()
    Enum.map(watches, &next_line!/1)
  end

  defp await_file!(path, deadline \\ System.monotonic_time(:millisecond) + 30_000) do
    cond do
      File.exists?(path) ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        flunk("the usage read never reached the scripted server")

      true ->
        Process.sleep(20)
        await_file!(path, deadline)
    end
  end

  # Runs `change` and requires the watch to print a line after it.
  defp on_line!(watches, change) do
    watches = List.wrap(watches)
    Enum.each(watches, &flush_lines/1)
    result = change.()
    for watch <- watches, do: assert(%{"results" => _} = next_line!(watch))
    result
  end

  # The watch behind the relay: explicit gateway settings name the relay, with
  # the organization credential the integration's discovery finds.
  # `disruption` is the relay's optional [class, "gap" | "reload"].
  defp start_filtered_watch!(ctx, disruption \\ []) do
    stats =
      Path.join(ctx.sandbox.dir, "firehose-filter-#{System.unique_integer([:positive])}.json")

    relay =
      Port.open({:spawn_executable, System.find_executable("python3")}, [
        :binary,
        :exit_status,
        {:line, 1024},
        args:
          [
            "-I",
            Path.expand("support/firehose_class_filter.py", __DIR__),
            Integer.to_string(ctx.port),
            "capacity.changed",
            stats
          ] ++ disruption
      ])

    {:os_pid, relay_pid} = Port.info(relay, :os_pid)
    on_exit(fn -> System.cmd("kill", [Integer.to_string(relay_pid)], stderr_to_stdout: true) end)

    port =
      receive do
        {^relay, {:data, {:eol, line}}} -> String.to_integer(String.trim(line))
        {^relay, {:exit_status, code}} -> flunk("the Firehose relay exited #{code}")
      after
        30_000 -> flunk("the Firehose relay did not start")
      end

    watch =
      start_watch!(ctx, [
        {"TIGHTBEAM_URL", "http://127.0.0.1:#{port}"},
        {"TIGHTBEAM_TOKEN", ctx.client.cli_token}
      ])

    Map.put(watch, :stats, stats)
  end

  defp stats!(%{stats: stats}), do: stats |> File.read!() |> JSON.decode!()

  defp assert_one_connection!(watch), do: assert(%{"websockets" => 1} = stats!(watch))

  defp stop_watch(%{port: port, pid: pid}) do
    System.cmd("kill", [Integer.to_string(pid)], stderr_to_stdout: true)
    Port.close(port)
  rescue
    ArgumentError -> :ok
  end

  defp standalone_members(members),
    do: %{"action" => "confirm", "confirmation" => "standalone", "members" => members}

  defp withdrawal(id), do: %{"action" => "withdraw", "attestationId" => id}

  defp post(ctx, body), do: SimClient.post_json(ctx.client, @verification, body)

  defp confirm!(ctx, body) do
    assert {200, %{"attestationId" => id}} = post(ctx, body)
    assert is_binary(id)
    id
  end

  # An agent session's own credential, as its workdir holds it.
  defp session_token!(ctx) do
    [%{"cliToken" => token} | _] =
      Substrate.query(ctx.base_dir, "SELECT cliToken FROM sessions WHERE cliToken IS NOT NULL")

    token
  end

  # The next sign-in leaves a Codex login whose credential names no account.
  defp choose_unidentified_sign_in!(ctx, account) do
    choose_sign_in!(ctx, account)
    path = Path.join([ctx.sandbox.dir, "sign-in", "login.json"])

    login =
      path
      |> File.read!()
      |> JSON.decode!()
      |> update_in(["tokens"], &Map.delete(&1, "account_id"))

    File.write!(path, JSON.encode!(login))
  end

  defp sign_in_path(ctx),
    do: Path.join(ctx.sandbox.dir, "sign-in") <> ":" <> System.get_env("PATH", "")
end
