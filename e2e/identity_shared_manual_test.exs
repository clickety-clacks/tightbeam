defmodule Tightbeam.E2E.IdentitySharedManualTest do
  # An admin replaces the org's shared operating manual with the packaged
  # CLI, and every archetype is served the new text: the org's own flat
  # archetype and a learned kungfu bundle's qualified one. Publishing the
  # earlier text through the same command reverses it.
  use Tightbeam.E2E.Case, area: "identity"

  @marker "E2E shared manual marker: every archetype reads this line."

  test "identity edit --operating-manual reaches flat and qualified archetypes and reverses",
       context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0"])
    user = ctx.client.user_id

    {:ok, _} = cli(ctx, ["learn", "uncle-enzo", "--as-user", user])
    archetypes = ["default", "uncle-enzo.generic"]

    before_status = Map.new(archetypes, &{&1, guidance(ctx, &1, user)})

    for {archetype, served} <- before_status do
      assert served != %{}, "identity status #{archetype} served no guidance"
      for {_harness, text} <- served, do: refute(text =~ @marker)
    end

    manual_path = Path.join([ctx.base_dir, "identity", "guidance", "operating-manual.md"])
    prior = File.read!(manual_path)
    prior_file = Path.join(ctx.sandbox.tmp, "manual-before.md")
    File.write!(prior_file, prior)

    edited_file = Path.join(ctx.sandbox.tmp, "manual.md")
    File.write!(edited_file, prior <> "\n## E2E shared section\n\n" <> @marker <> "\n")

    {:ok, published} =
      cli(ctx, ["identity", "edit", "--operating-manual", "--file", edited_file, "--as-user", user])

    published_revision = published["liveRevision"] || published["live_revision"]
    assert is_binary(published_revision), "edit returned #{inspect(published)}"
    assert status(ctx, user)["liveRevision"] == published_revision

    for archetype <- archetypes do
      served = guidance(ctx, archetype, user)

      for {harness, text} <- served,
          do: assert(text =~ @marker, "#{archetype}/#{harness} was not served the edited manual")
    end

    {:ok, reversed} =
      cli(ctx, ["identity", "edit", "--operating-manual", "--file", prior_file, "--as-user", user])

    reversed_revision = reversed["liveRevision"] || reversed["live_revision"]
    assert is_binary(reversed_revision) and reversed_revision != published_revision
    assert File.read!(manual_path) == prior

    for archetype <- archetypes do
      assert guidance(ctx, archetype, user) == before_status[archetype],
             "#{archetype} guidance did not return to its earlier text"
    end

    File.write!(
      Path.join(ctx.sandbox.dir, "shared-manual.txt"),
      "published=#{published_revision}\nreversed=#{reversed_revision}\n"
    )

    assert_rows(ctx, rows)
  end

  defp guidance(ctx, archetype, user) do
    {:ok, status} = cli(ctx, ["identity", "status", archetype, "--as-user", user])
    status["guidance"] || %{}
  end

  defp status(ctx, user) do
    {:ok, status} = cli(ctx, ["identity", "status", "--as-user", user])
    status
  end

  defp cli(ctx, args) do
    {out, code} =
      System.cmd(Path.join(ctx.base_dir, "bin/tightbeam"), args,
        cd: ctx.sandbox.dir,
        env: [
          {"HOME", ctx.sandbox.home},
          {"TMPDIR", ctx.sandbox.tmp},
          {"TIGHTBEAM_BASE_DIR", ctx.base_dir}
        ]
      )

    assert code == 0, "tightbeam #{Enum.join(args, " ")} exited #{code}: #{out}"
    {:ok, JSON.decode!(out)}
  end
end
