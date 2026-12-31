defmodule Tightbeam.E2E.SentinelWitnessTest do
  # A person learns a bundle whose sentinel declares a typed witness event, and
  # the watcher the gateway starts reports what it observed. Only a post from
  # that running launch is typed evidence: an identical retry, even from a later
  # launch, returns the stored occurrence; different content for the same
  # occurrence is refused; a post that only names the sentinel stays an
  # ordinary fact.
  #
  # Everything is synthetic. The bundle comes from a local repository that Git's
  # `url.insteadOf` stands in for github.com, and the watcher reads no API: it
  # runs `tightbeam sentinel post` for each request file this test drops into its
  # run directory and writes the CLI's reply next to it. Ordering of current
  # samples is not driven here because no CLI or REST read exposes it yet.
  use Tightbeam.E2E.Case, area: "sentinel-evidence", harnesses: ["claude"]

  @kit "witness-kit"
  @sentinel "witness-kit/watch"
  @head "witness-kit/watch/pull-head"
  @plain "witness-kit/watch/seen"
  @repo "github.com/example/widget"
  @a String.duplicate("a", 40)
  @b String.duplicate("b", 40)

  setup context do
    parent = self()

    ctx =
      journey_ctx(context, fn %{sandbox: sandbox} ->
        remotes = Path.join(sandbox.dir, "remotes")
        File.mkdir_p!(sandbox.home)

        File.write!(Path.join(sandbox.home, ".gitconfig"), """
        [url "file://#{remotes}/example/"]
          insteadOf = https://github.com/example/
        """)

        send(parent, {:remotes, remotes})
        []
      end)

    assert_received {:remotes, remotes}
    {ctx, rows} = walk(ctx, ["J0"])
    %{ctx: ctx, rows: rows, remotes: remotes}
  end

  test "a supervised watcher's typed observation is evidence; a named post is not",
       %{ctx: ctx, rows: rows, remotes: remotes} do
    # A witness event's details must be exactly scope and witness, and its type
    # one the gateway knows. Learning refuses anything else and publishes nothing.
    broken = Path.join(remotes, "example/witness-broken.git")
    commit!(broken, bundle(detail: "note"), "extra-detail")
    commit!(broken, bundle(type: "github.pull.head/v9"), "unknown-type")
    before = live(ctx)

    assert refused(ctx, ["learn", "example/witness-broken@extra-detail"]) =~
             "its details must be exactly scope and witness"

    assert refused(ctx, ["learn", "example/witness-broken@unknown-type"]) =~
             "witness must be one of"

    assert live(ctx) == before

    commit!(Path.join(remotes, "example/witness-kit.git"), bundle(), "v1")
    assert ok!(ctx, ["learn", "example/witness-kit"])["kungfu"] == @kit

    events = Map.new(ok!(ctx, ["sentinel", "events"])["events"], &{&1["qualified"], &1})
    assert events[@head]["witness"] == "github.pull.head/v1"
    assert Enum.map(events[@head]["details"], & &1["name"]) |> Enum.sort() == ~w(scope witness)
    refute Map.has_key?(events[@plain], "witness")

    ok!(ctx, ["sentinel", "enable", @sentinel])

    pull = %{"repo" => @repo, "pull" => 7}
    scope = canonical(pull)
    first = head(pull, "s1", 1, @a)

    # The watcher's own post is bound to its launch and typed.
    posted = watcher_post!(ctx, "first", @head, "k-first", scope, first)
    assert posted["qualifiedEvent"] == @head
    assert %{"kind" => "launch", "launchId" => launch} = posted["postOrigin"]
    fact = fact_id(posted)
    assert posted["event"]["scope"] == scope
    assert JSON.decode!(posted["event"]["payload"]["witness"]) == JSON.decode!(first)

    # The same occurrence again returns the stored fact: under the same key,
    # under a new key, read again later, and from the watcher's next launch.
    assert fact_id(watcher_post!(ctx, "same-key", @head, "k-first", scope, first)) == fact
    again = watcher_post!(ctx, "new-key", @head, "k-again", scope, first)
    assert fact_id(again) == fact
    assert again["postOrigin"] == %{"kind" => "launch", "launchId" => launch}

    # A later reading of the same occurrence, under the same wire key or a
    # fresh one, returns the committed fact with its first read time.
    reread = first |> JSON.decode!() |> Map.put("observedAt", 9_999) |> canonical()

    for {name, key} <- [{"reread-same-key", "k-first"}, {"reread-new-key", "k-reread"}] do
      kept = watcher_post!(ctx, name, @head, key, scope, reread)
      assert fact_id(kept) == fact
      assert kept["event"]["ts"] == posted["event"]["ts"]
      assert kept["event"]["payload"] == posted["event"]["payload"]
      assert JSON.decode!(kept["event"]["payload"]["witness"])["observedAt"] == 1_001
      assert kept["postOrigin"] == %{"kind" => "launch", "launchId" => launch}
    end

    ok!(ctx, ["sentinel", "disable", @sentinel])
    ok!(ctx, ["sentinel", "enable", @sentinel])
    await("the watcher's next launch", ctx, fn -> latest_launch(ctx) not in [nil, launch] end)

    relaunched = watcher_post!(ctx, "relaunched", @head, "k-relaunch", scope, first)
    assert fact_id(relaunched) == fact
    assert relaunched["postOrigin"] == %{"kind" => "launch", "launchId" => launch}

    # The new launch records a new occurrence under its own launch.
    second = watcher_post!(ctx, "second", @head, "k-second", scope, head(pull, "s2", 2, @b))
    assert %{"kind" => "launch", "launchId" => next_launch} = second["postOrigin"]
    refute next_launch == launch
    refute fact_id(second) == fact

    # Different content for a stored occurrence is a conflict; an observation
    # that does not match its type or its scope is refused. Nothing is filed.
    changed = head(pull, "s1", 1, @b)

    assert watcher_refused(ctx, "conflict", @head, "k-conflict", scope, changed) =~
             "different immutable content"

    other = canonical(%{"repo" => @repo, "pull" => 8})

    assert watcher_refused(ctx, "mis-scoped", @head, "k-scope", other, head(pull, "s3", 3, @a)) =~
             "scope must be the canonical JSON"

    malformed =
      first |> JSON.decode!() |> put_in(["result", "head"], "not-an-oid") |> canonical()

    assert watcher_refused(ctx, "malformed", @head, "k-bad", scope, malformed) =~
             "does not match github.pull.head/v1"

    # A correction must name an occurrence already recorded for the selection.
    stray = head(pull, "s4", 4, @a, "never-seen")

    assert watcher_refused(ctx, "stray-correction", @head, "k-stray", scope, stray) =~
             "correction must name a recorded occurrence"

    correction = head(pull, "s5", 5, @a, "s2")
    corrected = watcher_post!(ctx, "correction", @head, "k-fix", scope, correction)
    assert corrected["postOrigin"]["kind"] == "launch"

    # The same observation posted by name only, without the watcher's launch,
    # is an ordinary fact: filed anew, never matched to the stored occurrence.
    named = post!(ctx, @head, "k-named", ["scope=#{scope}", "witness=#{first}"])
    assert named["postOrigin"] == %{"kind" => "name-only"}
    refute fact_id(named) == fact

    assert fact_id(post!(ctx, @head, "k-named", ["scope=#{scope}", "witness=#{first}"])) ==
             fact_id(named)

    # Name-only posts keep their earlier behavior: no type is checked.
    loose = post!(ctx, @head, "k-loose", ["scope=#{scope}", "witness=not json"])
    assert loose["postOrigin"] == %{"kind" => "name-only"}
    plain = post!(ctx, @plain, "k-plain", ["scope=widget-7", "note=hello"])
    assert plain["postOrigin"] == %{"kind" => "name-only"}
    assert plain["event"]["payload"] == %{"scope" => "widget-7", "note" => "hello"}

    assert ok!(ctx, ["fact-get", "--kind", @plain, "--scope", "widget-7"])["fact"]["id"] ==
             fact_id(plain)

    assert_rows(ctx, rows)
  end

  defp head(pull, occurrence, sample, oid, corrects \\ nil) do
    canonical(%{
      "v" => 1,
      "type" => "github.pull.head/v1",
      "subject" => pull,
      "occurrence" => occurrence,
      "observedAt" => 1_000 + sample,
      "providerAt" => nil,
      "order" => %{"basis" => "serialized", "value" => sample},
      "result" => %{"state" => "open", "head" => oid, "base" => "refs/heads/main"},
      "corrects" => corrects
    })
  end

  defp bundle(opts \\ []) do
    type = Keyword.get(opts, :type, "github.pull.head/v1")

    extra =
      case opts[:detail] do
        nil -> ""
        name -> ~s(  { name = "#{name}", description = "Not allowed." },\n)
      end

    %{
      "manifest.toml" => """
      root_archetype = "#{@kit}.lead"
      purpose = "Report what a synthetic watcher observed."

      [[sentinels]]
      name = "watch"
      command = "sentinels/watch"
      requires = []

      [[sentinels.events]]
      name = "pull-head"
      description = "A pull request's head as the watcher read it."
      witness = "#{type}"
      details = [
        { name = "scope", description = "Canonical selection." },
        { name = "witness", description = "Typed observation JSON." },
      #{extra}]

      [[sentinels.events]]
      name = "seen"
      description = "Something the watcher noticed."
      details = [
        { name = "scope", description = "What it is about." },
        { name = "note", description = "Free text." },
      ]
      """,
      "archetypes/lead.toml" => """
      name = "lead"
      skills = ["#{@kit}-check"]

      [guidance]
      text = '#include "#{@kit}-lead.md"'
      """,
      "guidance/#{@kit}-lead.md" => "Watch.\n",
      "skills/#{@kit}-check/SKILL.md" => "---\nname: #{@kit}-check\ndescription: Check.\n---\n",
      "sentinels/watch" => watcher(),
      "README.md" => "# #{@kit}\n"
    }
  end

  # The synthetic watcher. It posts each request, one argument per line, once,
  # and records the CLI's output and exit status. Requests survive a restart and
  # are not posted twice.
  defp watcher do
    """
    #!/bin/sh
    mkdir -p requests replies
    while :; do
      for req in requests/*.args; do
        [ -e "$req" ] || continue
        name=$(basename "$req" .args)
        [ -e "replies/$name.code" ] && continue
        set --
        while IFS= read -r line; do set -- "$@" "$line"; done < "$req"
        tightbeam sentinel post "$@" > "replies/$name.out" 2>&1
        echo $? > "replies/$name.tmp" && mv "replies/$name.tmp" "replies/$name.code"
      done
      sleep 0.2
    done
    """
  end

  defp watcher_post!(ctx, name, event, key, scope, witness) do
    {out, code} = watcher_run(ctx, name, event, key, scope, witness)
    assert code == 0, "the watcher's post #{name} exited #{code}: #{out}"
    JSON.decode!(out)
  end

  defp watcher_refused(ctx, name, event, key, scope, witness) do
    {out, code} = watcher_run(ctx, name, event, key, scope, witness)
    assert code != 0, "the watcher's post #{name} was not refused: #{out}"
    out
  end

  defp watcher_run(ctx, name, event, key, scope, witness) do
    run = Path.join([ctx.base_dir, "sentinels", @kit, "watch"])
    requests = Path.join(run, "requests")
    File.mkdir_p!(requests)

    args =
      ["--event", event, "--key", key] ++
        ["--detail", "scope=#{scope}", "--detail", "witness=#{witness}"]
    tmp = Path.join(requests, name <> ".part")
    File.write!(tmp, Enum.map_join(args, "", &(&1 <> "\n")))
    File.rename!(tmp, Path.join(requests, name <> ".args"))

    code = Path.join([run, "replies", name <> ".code"])
    await("the watcher's post #{name}", ctx, fn -> File.exists?(code) end)
    out = File.read!(Path.join([run, "replies", name <> ".out"]))
    {out, code |> File.read!() |> String.trim() |> String.to_integer()}
  end

  # A post that only names the sentinel: the process name it would use, but no
  # launch credential.
  defp post!(ctx, event, key, details) do
    ok!(
      ctx,
      ["sentinel", "post", "--event", event, "--key", key] ++
        Enum.flat_map(details, &["--detail", &1]),
      as: ["--as-process", "sentinel:" <> @sentinel, "--owner", ctx.client.user_id]
    )
  end

  # The launch the gateway's sentinel log names for the watcher's newest start.
  defp latest_launch(ctx) do
    log = Path.join([ctx.base_dir, "sentinels", @kit, "watch", "sentinel.log"])

    with {:ok, text} <- File.read(log),
         [_ | _] = starts <- Regex.scan(~r{ start #{@sentinel} .* launch=(\S+)}, text) do
      starts |> List.last() |> List.last()
    else
      _ -> nil
    end
  end

  defp fact_id(reply), do: reply["event"]["factId"] || reply["event"]["id"]

  defp await(what, ctx, done?, tries \\ 240) do
    cond do
      done?.() ->
        :ok

      tries == 0 ->
        flunk("#{what} did not happen; sentinels: #{inspect(ok!(ctx, ["sentinel", "list"]))}")

      true ->
        Process.sleep(250)
        await(what, ctx, done?, tries - 1)
    end
  end

  # Compact JSON with sorted keys, as a watcher writes it.
  defp canonical(map) when is_map(map) do
    pairs =
      map
      |> Enum.sort_by(fn {key, _value} -> key end)
      |> Enum.map_join(",", fn {key, value} -> JSON.encode!(key) <> ":" <> canonical(value) end)

    "{" <> pairs <> "}"
  end

  defp canonical(list) when is_list(list),
    do: "[" <> Enum.map_join(list, ",", &canonical/1) <> "]"
  defp canonical(value), do: JSON.encode!(value)

  defp live(ctx), do: ok!(ctx, ["identity", "status"])["liveRevision"]

  # Replaces the repository's files with `files` as one tagged commit.
  defp commit!(bare, files, tag) do
    work = bare <> ".work"

    unless File.dir?(work) do
      File.mkdir_p!(work)
      git!(work, ["init", "--quiet", "--initial-branch=main"])
      git!(work, ["init", "--quiet", "--bare", "--initial-branch=main", bare])
    end

    for entry <- File.ls!(work), entry != ".git", do: File.rm_rf!(Path.join(work, entry))

    for {path, body} <- files do
      File.mkdir_p!(Path.dirname(Path.join(work, path)))
      File.write!(Path.join(work, path), body)
    end

    File.chmod!(Path.join(work, "sentinels/watch"), 0o755)
    git!(work, ["add", "-A"])
    git!(work, ["-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-qm", tag])
    git!(work, ["tag", tag])
    git!(work, ["push", "--quiet", "--tags", bare, "main"])
    git!(work, ["rev-parse", "HEAD"])
  end

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
    String.trim(out)
  end

  defp ok!(ctx, args, opts \\ []) do
    {out, code} = cli(ctx, args, opts)
    assert code == 0, "tightbeam #{Enum.join(args, " ")} exited #{code}: #{out}"
    JSON.decode!(out)
  end

  defp refused(ctx, args) do
    {out, code} = cli(ctx, args, [])
    assert code != 0, "tightbeam #{Enum.join(args, " ")} was not refused: #{out}"
    out
  end

  defp cli(ctx, args, opts) do
    System.cmd(
      Path.join(ctx.base_dir, "bin/tightbeam"),
      args ++ Keyword.get(opts, :as, ["--as-user", ctx.client.user_id]),
      cd: ctx.sandbox.dir,
      stderr_to_stdout: true,
      env: [
        {"HOME", ctx.sandbox.home},
        {"TMPDIR", ctx.sandbox.tmp},
        {"TIGHTBEAM_BASE_DIR", ctx.base_dir}
      ]
    )
  end
end
