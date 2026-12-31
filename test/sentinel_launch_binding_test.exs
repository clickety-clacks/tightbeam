defmodule Tightbeam.SentinelLaunchBindingTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{DB, Gateway, Identity, Placement, Schema}
  alias Tightbeam.{SentinelLaunches, SentinelSupervisor, Sentinels}

  @watch "alpha/watch"
  @event "alpha/watch/seen"
  @other_event "beta/watch/seen"

  setup do
    index = String.to_integer(System.get_env("GIT_CONFIG_COUNT", "0"))

    System.put_env(%{
      "GIT_CONFIG_COUNT" => Integer.to_string(index + 1),
      "GIT_CONFIG_KEY_#{index}" => "maintenance.auto",
      "GIT_CONFIG_VALUE_#{index}" => "false"
    })

    # An outer value must never reach a child or stand in for its credential.
    System.put_env("TIGHTBEAM_SENTINEL_LAUNCH", "inherited-credential")
    on_exit(fn -> System.delete_env("TIGHTBEAM_SENTINEL_LAUNCH") end)

    root =
      Path.join(System.tmp_dir!(), "tb-sentinel-launch-#{System.unique_integer([:positive])}")

    bundles = Path.join(root, "kungfu")
    base = Path.join(root, "runtime")
    Enum.each(~w(alpha beta), &write_bundle!(bundles, &1))

    previous = Application.get_env(:tightbeam, :kungfu_bundle_root_dir)
    Application.put_env(:tightbeam, :kungfu_bundle_root_dir, bundles)

    db = :"sentinel_launch_db_#{System.unique_integer([:positive])}"
    start_supervised!({DB, path: ":memory:", name: db})
    :ok = Schema.ensure_all(db)
    :ok = DB.execute(db, "INSERT INTO users(userId,isAdmin,createdAt) VALUES ('carla',1,1)")

    Identity.init!(base)

    for bundle <- ~w(alpha beta) do
      {:ok, candidate} = Identity.learn!(base, bundle, "test")
      {:ok, _revision} = Identity.publish_live!(base, candidate)
    end

    on_exit(fn ->
      if previous,
        do: Application.put_env(:tightbeam, :kungfu_bundle_root_dir, previous),
        else: Application.delete_env(:tightbeam, :kungfu_bundle_root_dir)

      File.rm_rf!(root)
    end)

    host = Placement.local_host_name()
    scheduler = :"sentinel_launch_scheduler_#{System.unique_integer([:positive])}"

    %{
      base: base,
      db: db,
      host: host,
      handlers: Gateway.handlers(%{db: db, base_dir: base, wake_scheduler: scheduler})
    }
  end

  test "a post with its child's credential is bound to that exact launch", ctx do
    enable!(ctx, @watch)
    start_supervisor!(ctx)
    credential = child_credential!(ctx, "alpha")
    refute credential in ["", "inherited-credential"]

    [launch] = launches(ctx)
    sha = :crypto.hash(:sha256, command_bytes("alpha")) |> Base.encode16(case: :lower)
    assert %{sentinel: @watch, host: host, command_sha256: ^sha, ended_at: nil} = launch
    assert host == ctx.host
    assert %{command_sha256: ^sha} = Sentinels.states(ctx.db, ctx.host)[@watch]
    refute inspect(launch) =~ credential

    log = File.read!(Path.join([ctx.base, "sentinels", "alpha", "watch", "sentinel.log"]))
    assert log =~ "launch=#{launch.launch_id}"
    refute log =~ credential

    bound = post!(ctx, "first", credential)
    assert bound.post_origin == %{kind: "launch", launch_id: launch.launch_id}

    assert %{launch_id: launch_id, sentinel: @watch, revision: revision} =
             SentinelLaunches.origin(ctx.db, bound.event.fact_id)

    assert launch_id == launch.launch_id
    assert is_binary(revision) and revision != ""

    # A retried post returns the same fact and the binding it was filed with.
    assert post!(ctx, "first", credential) == bound
  end

  test "posts the gateway cannot tie to a running child keep name-only behavior", ctx do
    enable!(ctx, @watch)
    enable!(ctx, "beta/watch")
    start_supervisor!(ctx)
    alpha = child_credential!(ctx, "alpha")

    plain = post!(ctx, "plain", nil)
    assert plain.post_origin == %{kind: "name-only"}
    assert plain.event.kind == @event
    assert plain.event.payload == %{"item" => "plain"}
    assert SentinelLaunches.origin(ctx.db, plain.event.fact_id) == :name_only

    # The right credential under a name the caller chose is not proof.
    renamed = post!(ctx, "renamed", alpha, process: "sentinel:beta/watch")
    assert renamed.post_origin == %{kind: "name-only"}

    # Nor does one sentinel's credential vouch for another sentinel's event.
    other = post!(ctx, "other", alpha, event: @other_event, process: "sentinel:alpha/watch")
    assert other.post_origin == %{kind: "name-only"}

    unknown = post!(ctx, "unknown", "not-a-credential")
    assert unknown.post_origin == %{kind: "name-only"}
  end

  test "a stopped child's credential no longer binds and a new start supersedes", ctx do
    enable!(ctx, @watch)
    supervisor = start_supervisor!(ctx)
    first = child_credential!(ctx, "alpha")
    [first_launch] = launches(ctx)

    {:ok, sentinel} = Sentinels.resolve(ctx.base, @watch)
    {:ok, _} = Sentinels.disable(ctx.db, ctx.host, sentinel)
    :ok = SentinelSupervisor.reconcile(supervisor)

    assert %{ended_at: ended_at, end_reason: "stopped"} =
             SentinelLaunches.get(ctx.db, first_launch.launch_id)

    assert is_integer(ended_at)
    assert post!(ctx, "after-stop", first).post_origin == %{kind: "name-only"}

    File.rm!(Path.join([ctx.base, "sentinels", "alpha", "watch", "env.out"]))
    enable!(ctx, @watch)
    :ok = SentinelSupervisor.reconcile(supervisor)
    second = child_credential!(ctx, "alpha")
    refute second == first

    assert [%{ended_at: nil} = second_launch] = Enum.filter(launches(ctx), &is_nil(&1.ended_at))
    refute second_launch.launch_id == first_launch.launch_id
    assert second_launch.seq > first_launch.seq
    assert post!(ctx, "second", second).post_origin.launch_id == second_launch.launch_id
  end

  test "a starting supervisor closes launches its predecessor left open", ctx do
    {orphan, credential} =
      SentinelLaunches.open(ctx.db, %{
        host: ctx.host,
        sentinel: @watch,
        revision: nil,
        command_sha256: String.duplicate("0", 64),
        started_at: System.system_time(:millisecond)
      })

    assert post!(ctx, "orphan-before", credential).post_origin.launch_id == orphan

    start_supervisor!(ctx)

    assert wait_until(fn ->
             match?(%{end_reason: "supervisor-restart"}, SentinelLaunches.get(ctx.db, orphan))
           end)

    assert post!(ctx, "orphan-after", credential).post_origin == %{kind: "name-only"}
  end

  defp post!(ctx, item, credential, opts \\ []) do
    process = Keyword.get(opts, :process, "sentinel:" <> @watch)
    params = %{event: Keyword.get(opts, :event, @event), key: item, detail: ["item=" <> item]}
    params = if credential, do: Map.put(params, :launch, credential), else: params

    result =
      ctx.handlers["sentinel-post"].(%{
        verb: "sentinel-post",
        origin: "process:" <> process,
        principal: {:process, process},
        params: params
      })

    assert %{event: %{fact_id: _}} = result
    result
  end

  defp launches(ctx) do
    {:ok, ids} =
      DB.query(ctx.db, "SELECT launchId FROM sentinel_launches ORDER BY startedAt, rowid")

    Enum.map(ids, fn [id] -> SentinelLaunches.get(ctx.db, id) end)
  end

  defp child_credential!(ctx, bundle) do
    env_file = Path.join([ctx.base, "sentinels", bundle, "watch", "env.out"])
    assert wait_until(fn -> File.exists?(env_file) and File.read!(env_file) =~ "END_OF_ENV" end)

    values =
      for line <- String.split(File.read!(env_file), "\n", trim: true),
          [name, value] <- [String.split(line, "=", parts: 2)],
          name == "TIGHTBEAM_SENTINEL_LAUNCH",
          do: value

    assert [credential] = values
    credential
  end

  defp enable!(ctx, qualified) do
    {:ok, sentinel} = Sentinels.resolve(ctx.base, qualified)
    {:ok, %{state: "enabled"}} = Sentinels.enable(ctx.db, ctx.host, sentinel, "user:carla")
  end

  defp start_supervisor!(ctx) do
    start_supervised!(
      {SentinelSupervisor,
       db: ctx.db,
       base_dir: ctx.base,
       cli_bin: "/synthetic/cli/bin/tightbeam",
       host: ctx.host,
       name: :"sentinel_launch_supervisor_#{System.unique_integer([:positive])}"}
    )
  end

  defp write_bundle!(root, bundle) do
    dir = Path.join(root, bundle)
    File.mkdir_p!(Path.join(dir, "sentinels"))
    File.write!(Path.join(dir, "sentinels/watch"), command_bytes(bundle))
    File.chmod!(Path.join(dir, "sentinels/watch"), 0o755)

    File.write!(Path.join(dir, "manifest.toml"), """
    purpose = "Synthetic launch binding proof for #{bundle}."
    root_archetype = "default"

    [[sentinels]]
    name = "watch"
    command = "sentinels/watch"
    requires = []

    [[sentinels.events]]
    name = "seen"
    description = "A synthetic observation."
    details = [
      { name = "item", description = "A synthetic item name." },
    ]
    """)
  end

  # Records its environment, then waits to be stopped.
  defp command_bytes(bundle) do
    "#!/bin/sh\n# #{bundle}\nenv > env.tmp\necho END_OF_ENV >> env.tmp\nmv env.tmp env.out\nexec sleep 600\n"
  end

  # Check-side wait: how long to watch for an effect, never a setup budget.
  defp wait_until(fun, deadline \\ System.monotonic_time(:millisecond) + 20_000) do
    cond do
      fun.() ->
        true

      System.monotonic_time(:millisecond) > deadline ->
        false

      true ->
        Process.sleep(20)
        wait_until(fun, deadline)
    end
  end
end
