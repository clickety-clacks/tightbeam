defmodule Tightbeam.E2E.IdentitySharedGuidanceTest do
  # Publish a named include through the packaged CLI, read the served
  # identity, then republish the original bytes and verify exact reversal.
  use Tightbeam.E2E.Case, area: "identity"

  @marker "E2E included guidance marker: every archetype reads this line."

  test "identity edit --guidance changes included text and reverses",
       context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0"])
    user = ctx.client.user_id

    archetypes = ["default"]
    prior = "Organization policy before editing.\n"
    prior_file = Path.join(ctx.sandbox.tmp, "policy-before.md")
    File.write!(prior_file, prior)

    {:ok, _} =
      cli(ctx, [
        "identity",
        "edit",
        "--guidance",
        "org-policy",
        "--file",
        prior_file,
        "--as-user",
        user
      ])

    manifest_path = Path.join([ctx.base_dir, "identity", "archetypes", "default.toml"])
    manifest_file = Path.join(ctx.sandbox.tmp, "default.toml")
    manifest = File.read!(manifest_path)

    File.write!(
      manifest_file,
      String.replace(
        manifest,
        ~s(#include "operating-manual.md"),
        ~s(#include "operating-manual.md"\n#include "org-policy.md")
      )
    )

    {:ok, _} =
      cli(ctx, [
        "identity",
        "edit",
        "default",
        "--manifest",
        "--file",
        manifest_file,
        "--as-user",
        user
      ])

    before_status = Map.new(archetypes, &{&1, guidance(ctx, &1, user)})

    for {archetype, served} <- before_status do
      assert served != %{}, "identity status #{archetype} served no guidance"

      for {_harness, text} <- served do
        assert text =~ prior
        refute text =~ @marker
      end
    end

    guidance_path = Path.join([ctx.base_dir, "identity", "guidance", "org-policy.md"])
    edited_file = Path.join(ctx.sandbox.tmp, "manual.md")
    File.write!(edited_file, prior <> "\n## E2E shared section\n\n" <> @marker <> "\n")

    {:ok, published} =
      cli(ctx, [
        "identity",
        "edit",
        "--guidance",
        "org-policy",
        "--file",
        edited_file,
        "--as-user",
        user
      ])

    published_revision = published["liveRevision"] || published["live_revision"]
    assert is_binary(published_revision), "edit returned #{inspect(published)}"
    assert status(ctx, user)["liveRevision"] == published_revision

    for archetype <- archetypes do
      served = guidance(ctx, archetype, user)
      assert Map.keys(served) == Map.keys(before_status[archetype])

      for {harness, text} <- served,
          do:
            assert(text =~ @marker, "#{archetype}/#{harness} was not served the edited guidance")
    end

    {:ok, reversed} =
      cli(ctx, [
        "identity",
        "edit",
        "--guidance",
        "org-policy",
        "--file",
        prior_file,
        "--as-user",
        user
      ])

    reversed_revision = reversed["liveRevision"] || reversed["live_revision"]
    assert is_binary(reversed_revision) and reversed_revision != published_revision
    assert File.read!(guidance_path) == prior

    for archetype <- archetypes do
      assert guidance(ctx, archetype, user) == before_status[archetype],
             "#{archetype} guidance did not return to its earlier text"
    end

    File.write!(
      Path.join(ctx.base_dir, "shared-guidance.log"),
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
