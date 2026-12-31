defmodule Tightbeam.E2E.KungfuGithubTest do
  # A person learns a kungfu bundle from GitHub, updates it with relearn and
  # unlearns it, all through the packaged CLI. The sandbox has no outside
  # network, so Git's own configuration stands local repositories in for
  # github.com: `url.insteadOf` for a public one, and an `ssh` that opens only
  # with the host's key for a private one.
  use Tightbeam.E2E.Case, area: "identity"

  @repo "https://github.com/acme/team-kungfu"

  setup context do
    parent = self()

    ctx =
      journey_ctx(context, fn %{sandbox: sandbox} ->
        remotes = Path.join(sandbox.dir, "remotes")
        ssh = Path.join(sandbox.dir, "ssh")
        File.mkdir_p!(sandbox.home)

        File.write!(ssh, """
        #!/bin/sh
        for last; do :; done
        cd '#{remotes}/private' && exec sh -c "$last"
        """)

        File.chmod!(ssh, 0o755)

        File.write!(Path.join(sandbox.home, ".gitconfig"), """
        [url "file://#{remotes}/acme/"]
          insteadOf = https://github.com/acme/
        [core]
          sshCommand = #{ssh}
        """)

        send(parent, {:remotes, remotes})
        []
      end)

    assert_received {:remotes, remotes}
    {ctx, rows} = walk(ctx, ["J0"])
    %{ctx: ctx, rows: rows, remotes: remotes}
  end

  test "learn, relearn and unlearn a bundle at the root of a repository",
       %{ctx: ctx, rows: rows, remotes: remotes} do
    repo = Path.join(remotes, "acme/team-kungfu.git")

    # More files than one command argument can name, a name Git would quote, and
    # the receipt of the organization this bundle was copied from.
    extra =
      for n <- 1..1500, into: %{}, do: {"skills/ops-kit-check/reference/topic-#{n}.md", "#{n}\n"}

    first =
      bundle("ops-kit", "First guidance.")
      |> Map.merge(extra)
      |> Map.put("skills/ops-kit-check/café.md", "Café.\n")
      |> Map.put("guidance/ops-kit-café.md", "Café guidance.\n")
      |> Map.update!("archetypes/lead.toml", fn toml ->
        String.replace(toml, ~s('#include "ops-kit-lead.md"'), """
        '''
        #include "ops-kit-lead.md"
        #include "ops-kit-café.md"
        '''\
        """)
      end)
      |> Map.put("installed.toml", "name = \"elsewhere\"\npaths = []\n")

    v1 = commit!(repo, first, "v1")

    learned = ok!(ctx, ["learn", "acme/team-kungfu"])
    assert learned["state"] == "published"
    assert learned["kungfu"] == "ops-kit"
    assert learned["source"] == %{"repo" => @repo, "commit" => v1}
    assert receipt(ctx, "ops-kit")["source"] == %{"repo" => @repo, "commit" => v1}
    assert served(ctx, "ops-kit.lead") =~ "First guidance."
    assert served(ctx, "ops-kit.lead") =~ "Café guidance."

    # The bundle is validated and installed whole; the repository's own files
    # stay out of the organization's shared folders.
    installed = Path.join(ctx.base_dir, "identity")
    assert executable?(Path.join(installed, "kungfu/ops-kit/sentinels/watch"))
    assert File.regular?(Path.join(installed, "skills/ops-kit-check/SKILL.md"))
    assert File.regular?(Path.join(installed, "kungfu/ops-kit/README.md"))
    refute File.exists?(Path.join(installed, "README.md"))
    refute File.exists?(Path.join(installed, "kungfu/ops-kit/.github"))

    # Explicit reinstalls must restore unchanged files without an intervening
    # relearn resetting the import baseline.
    assert_complete_bundle(ctx, "ops-kit", first)
    assert ok!(ctx, ["unlearn", "ops-kit"])["state"] == "published"
    learned = ok!(ctx, ["learn", "acme/team-kungfu"])
    assert learned["state"] == "published"
    assert_complete_bundle(ctx, "ops-kit", first)
    assert receipt(ctx, "ops-kit")["source"] == %{"repo" => @repo, "commit" => v1}
    assert git!(installed, ["status", "--porcelain"]) == ""

    # Learning it again changes nothing, even after the repository moved on.
    second = Map.put(first, "guidance/ops-kit-lead.md", "Second guidance.\n")
    v2 = commit!(repo, second, "v2")
    again = ok!(ctx, ["learn", @repo])
    assert again["state"] == "already-learned"
    assert again["source"]["commit"] == v1
    assert again["liveRevision"] == learned["liveRevision"]

    # Learning another bundle keeps this one as it is.
    assert ok!(ctx, ["learn", "sentinels"])["state"] == "published"
    assert receipt(ctx, "ops-kit")["source"]["commit"] == v1
    assert File.regular?(Path.join(installed, "skills/ops-kit-check/café.md"))
    assert File.regular?(Path.join(installed, "skills/ops-kit-check/reference/topic-1500.md"))

    relearned = ok!(ctx, ["identity", "relearn"])
    assert relearned["state"] == "published"

    assert relearned["kungfuSources"] == [
             %{
               "kungfu" => "ops-kit",
               "state" => "fetched",
               "source" => %{"repo" => @repo, "commit" => v2}
             }
           ]

    assert receipt(ctx, "ops-kit")["source"]["commit"] == v2
    assert served(ctx, "ops-kit.lead") =~ "Second guidance."

    # Relearn to a named ref records that ref, and later relearns stay on it.
    pinned = ok!(ctx, ["identity", "relearn", "acme/team-kungfu@v1"])
    assert pinned["state"] == "published"
    assert served(ctx, "ops-kit.lead") =~ "First guidance."
    assert ok!(ctx, ["identity", "relearn"])["state"] == "published"

    assert receipt(ctx, "ops-kit")["source"] == %{
             "repo" => @repo,
             "ref" => "v1",
             "commit" => v1
           }

    # Reinstall a newer ref directly: changed and unchanged imported paths
    # must both return, including every file in the large skills tree.
    assert ok!(ctx, ["unlearn", "ops-kit"])["state"] == "published"
    assert ok!(ctx, ["learn", "acme/team-kungfu@v2"])["state"] == "published"
    assert_complete_bundle(ctx, "ops-kit", second)
    assert receipt(ctx, "ops-kit")["source"] == %{"repo" => @repo, "ref" => "v2", "commit" => v2}
    assert git!(installed, ["status", "--porcelain"]) == ""
    assert ok!(ctx, ["identity", "relearn", "acme/team-kungfu@v1"])["state"] == "published"

    # An update the validator refuses changes nothing, and the next one works.
    broken = Map.delete(bundle("ops-kit", "Broken."), "guidance/ops-kit-lead.md")
    commit!(repo, broken, "broken")
    before = live(ctx)
    assert refused(ctx, ["identity", "relearn", "acme/team-kungfu@broken"]) =~ "ops-kit-lead.md"
    assert live(ctx) == before
    assert receipt(ctx, "ops-kit")["source"]["commit"] == v1
    assert git!(installed, ["status", "--porcelain"]) == ""

    # A repository that cannot be read does not cost the organization its bundle.
    File.rename!(repo, repo <> ".gone")
    kept = ok!(ctx, ["identity", "relearn"])
    assert kept["state"] == "published"

    assert [%{"kungfu" => "ops-kit", "state" => "kept", "reason" => reason}] =
             kept["kungfuSources"]

    assert reason =~ "could not fetch acme/team-kungfu@v1"
    assert served(ctx, "ops-kit.lead") =~ "First guidance."
    File.rename!(repo <> ".gone", repo)

    # A local edit that collides with an update is the organization's to settle.
    guidance = Path.join(installed, "guidance/ops-kit-lead.md")
    edited = Path.join(ctx.sandbox.tmp, "lead.md")
    File.write!(edited, "Our own guidance.\n")
    ok!(ctx, ["identity", "edit", "--guidance", "ops-kit-lead", "--file", edited])
    conflicted = ok!(ctx, ["identity", "relearn", "acme/team-kungfu@v2"])
    assert conflicted["state"] == "relearn-conflicted"
    assert conflicted["conflictingPaths"] == ["guidance/ops-kit-lead.md"]
    File.write!(guidance, "Our own second guidance.\n")
    git!(installed, ["add", "-A", "--", "guidance/ops-kit-lead.md"])
    assert ok!(ctx, ["identity", "relearn", "--resolve"])["state"] == "published"
    assert served(ctx, "ops-kit.lead") =~ "Our own second guidance."
    assert receipt(ctx, "ops-kit")["source"] == %{"repo" => @repo, "ref" => "v2", "commit" => v2}

    assert ok!(ctx, ["unlearn", "ops-kit"])["state"] == "published"
    refute File.exists?(Path.join(installed, "kungfu/ops-kit"))
    refute File.exists?(Path.join(installed, "skills/ops-kit-check"))
    refute File.exists?(guidance)
    assert git!(installed, ["status", "--porcelain"]) == ""

    # After a relearn, as for a shipped bundle, it can be learned again.
    assert ok!(ctx, ["identity", "relearn"])["kungfuSources"] == []
    assert ok!(ctx, ["learn", "acme/team-kungfu@v1"])["state"] == "published"
    assert served(ctx, "ops-kit.lead") =~ "First guidance."

    # A genuine add/add collision still requires resolution. Deleting a
    # different imported file while settling it must not publish an incomplete
    # bundle or quietly shorten the receipt.
    assert ok!(ctx, ["unlearn", "ops-kit"])["state"] == "published"
    organization_guidance = "Organization guidance before installing.\n"
    File.write!(guidance, organization_guidance)
    git!(installed, ["add", "-A"])
    git!(installed, [
      "-c",
      "user.name=t",
      "-c",
      "user.email=t@example.com",
      "commit",
      "-qm",
      "Organization guidance"
    ])
    before = live(ctx)
    conflicted = ok!(ctx, ["learn", "acme/team-kungfu@v2"])
    assert conflicted["state"] == "relearn-conflicted"
    assert conflicted["conflictingPaths"] == ["guidance/ops-kit-lead.md"]
    # Keep the organization's version when settling the real conflict.
    File.write!(guidance, organization_guidance)
    git!(installed, ["add", "--", "guidance/ops-kit-lead.md"])
    missing = "skills/ops-kit-check/reference/topic-1500.md"
    git!(installed, ["rm", "--", missing])
    assert refused(ctx, ["identity", "relearn", "--resolve"]) =~ missing
    assert live(ctx) == before
    refute File.exists?(Path.join(installed, "kungfu/ops-kit/installed.toml"))
    assert git!(installed, ["rev-parse", "--verify", "MERGE_HEAD"]) != ""
    git!(installed, ["checkout", "MERGE_HEAD", "--", missing])
    assert ok!(ctx, ["identity", "relearn", "--resolve"])["state"] == "published"
    assert_complete_bundle(
      ctx,
      "ops-kit",
      Map.put(second, "guidance/ops-kit-lead.md", organization_guidance),
      ["guidance/ops-kit-lead.md"]
    )

    resolved_receipt = receipt(ctx, "ops-kit")
    assert resolved_receipt["source"] == %{"repo" => @repo, "ref" => "v2", "commit" => v2}
    refute "guidance/ops-kit-lead.md" in resolved_receipt["paths"]
    assert served(ctx, "ops-kit.lead") =~ String.trim(organization_guidance)
    assert ok!(ctx, ["unlearn", "ops-kit"])["state"] == "published"
    assert File.read!(guidance) == organization_guidance
    for path <- resolved_receipt["paths"], do: refute(File.exists?(Path.join(installed, path)))
    refute File.exists?(Path.join(installed, "kungfu/ops-kit/installed.toml"))

    # The shipped bundle uses the same reinstall path. Preserve its whole
    # receipt and compare every owned file, including non-guidance files.
    shipped = receipt(ctx, "sentinels")
    shipped_files = Map.new(shipped["paths"], &{&1, File.read!(Path.join(installed, &1))})
    assert map_size(shipped_files) > 0
    assert ok!(ctx, ["unlearn", "sentinels"])["state"] == "published"
    for path <- shipped["paths"], do: refute(File.exists?(Path.join(installed, path)))
    assert ok!(ctx, ["learn", "sentinels"])["state"] == "published"
    assert receipt(ctx, "sentinels") == shipped
    for {path, bytes} <- shipped_files, do: assert(File.read!(Path.join(installed, path)) == bytes)
    assert git!(installed, ["status", "--porcelain"]) == ""

    assert_rows(ctx, rows)
  end

  test "learn a bundle from a subfolder, at a ref, and from a private repository",
       %{ctx: ctx, rows: rows, remotes: remotes} do
    several =
      Map.merge(
        nest("bundles/alpha", bundle("alpha", "Alpha one.")),
        nest("bundles/beta", bundle("beta", "Beta one."))
      )

    one = commit!(Path.join(remotes, "acme/several.git"), several, "one")
    changed = Map.merge(several, nest("bundles/beta", bundle("beta", "Beta two.")))
    commit!(Path.join(remotes, "acme/several.git"), changed, "two")

    # A commit, and the address GitHub shows for a folder at a tag.
    alpha = ok!(ctx, ["learn", "acme/several/bundles/alpha@#{one}"])
    assert alpha["kungfu"] == "alpha"

    beta =
      ok!(ctx, ["learn", "https://github.com/acme/several/tree/one/bundles/beta"])

    assert beta["source"] == %{
             "repo" => "https://github.com/acme/several",
             "path" => "bundles/beta",
             "ref" => "one",
             "commit" => one
           }

    assert served(ctx, "beta.lead") =~ "Beta one."
    assert served(ctx, "alpha.lead") =~ "Alpha one."

    private =
      commit!(
        Path.join(remotes, "private/closed/kit.git"),
        bundle("closed-kit", "Private."),
        "v1"
      )

    closed = ok!(ctx, ["learn", "closed/kit"])
    assert closed["source"] == %{"repo" => "https://github.com/closed/kit", "commit" => private}
    assert served(ctx, "closed-kit.lead") =~ "Private."

    # The same validator refuses a broken bundle, and nothing is published.
    broken = Map.delete(bundle("broken", "Broken."), "guidance/broken-lead.md")
    commit!(Path.join(remotes, "acme/broken.git"), broken, "v1")
    before = live(ctx)
    assert refused(ctx, ["learn", "acme/broken"]) =~ "broken-lead.md"
    assert refused(ctx, ["learn", "acme/several"]) =~ "is not a kungfu bundle"

    assert refused(ctx, ["learn", "acme/broken@nope"]) =~
             "no tag, branch or commit nope"

    assert refused(ctx, ["learn", "acme/several/bundles/beta@two"]) =~
             "identity relearn acme/several/bundles/beta@two"

    assert live(ctx) == before
    refute File.exists?(Path.join(ctx.base_dir, "identity/kungfu/broken"))
    assert ok!(ctx, ["learn", "sentinels"])["state"] == "published"

    assert_rows(ctx, rows)
  end

  defp bundle(name, guidance) do
    %{
      "manifest.toml" => """
      root_archetype = "#{name}.lead"
      purpose = "Run a small team."

      [[sentinels]]
      name = "watch"
      command = "sentinels/watch"
      requires = []
      """,
      "archetypes/lead.toml" => """
      name = "lead"
      skills = ["#{name}-check"]

      [guidance]
      text = '#include "#{name}-lead.md"'
      """,
      "guidance/#{name}-lead.md" => guidance <> "\n",
      "skills/#{name}-check/SKILL.md" => "---\nname: #{name}-check\ndescription: Check.\n---\n",
      "sentinels/watch" => "#!/bin/sh\nexec sleep 60\n",
      "README.md" => "# #{name}\n",
      ".github/workflows/ci.yml" => "on: push\n"
    }
  end

  defp assert_complete_bundle(ctx, name, files, unowned \\ []) do
    expected =
      files
      |> Map.drop(["installed.toml", ".github/workflows/ci.yml"])
      |> Map.new(fn {path, bytes} ->
        destination =
          if path in ["manifest.toml", "README.md", "sentinels/watch"] or
               String.starts_with?(path, "archetypes/"),
             do: "kungfu/#{name}/#{path}",
             else: path

        {destination, bytes}
      end)

    owned_paths = expected |> Map.drop(unowned) |> Map.keys() |> Enum.sort()
    assert Enum.sort(receipt(ctx, name)["paths"]) == owned_paths
    for {path, bytes} <- expected do
      assert File.read!(Path.join([ctx.base_dir, "identity", path])) == bytes
    end
  end

  defp nest(folder, files),
    do: Map.new(files, fn {path, body} -> {Path.join(folder, path), body} end)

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

  defp executable?(path), do: Bitwise.band(File.stat!(path).mode, 0o111) != 0

  defp receipt(ctx, name) do
    [ctx.base_dir, "identity/kungfu", name, "installed.toml"]
    |> Path.join()
    |> File.read!()
    |> Toml.decode!()
  end

  defp live(ctx), do: ok!(ctx, ["identity", "status"])["liveRevision"]

  defp served(ctx, archetype) do
    guidance = ok!(ctx, ["identity", "status", archetype])["guidance"] || %{}
    assert guidance != %{}, "identity status #{archetype} served no guidance"
    guidance |> Map.values() |> Enum.join("\n")
  end

  defp ok!(ctx, args) do
    {out, code} = cli(ctx, args)
    assert code == 0, "tightbeam #{Enum.join(args, " ")} exited #{code}: #{out}"
    JSON.decode!(out)
  end

  defp refused(ctx, args) do
    {out, code} = cli(ctx, args)
    assert code != 0, "tightbeam #{Enum.join(args, " ")} was not refused: #{out}"
    out
  end

  defp cli(ctx, args) do
    System.cmd(
      Path.join(ctx.base_dir, "bin/tightbeam"),
      args ++ ["--as-user", ctx.client.user_id],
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
