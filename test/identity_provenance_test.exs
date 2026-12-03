defmodule Tightbeam.Identity.ProvenanceTest do
  use ExUnit.Case, async: true

  alias Tightbeam.Identity.Provenance

  setup do
    base_dir =
      Path.join(System.tmp_dir!(), "identity-provenance-#{System.unique_integer([:positive])}")

    File.mkdir_p!(Path.join(base_dir, "identity/kungfu/agentic-engineering"))

    on_exit(fn -> File.rm_rf!(base_dir) end)

    %{base_dir: base_dir, identity_dir: Path.join(base_dir, "identity")}
  end

  test "a receipt owns its recorded item path even after the item is edited", ctx do
    receipt = Path.join(ctx.base_dir, "identity/kungfu/agentic-engineering/installed.toml")

    File.write!(
      receipt,
      "name = \"agentic-engineering\"\npaths = [\"archetypes/coder.toml\"]\n"
    )

    assert :substrate ==
             Provenance.owner_for_path(ctx.base_dir, "identity/archetypes/support-agent.toml")

    assert {:kungfu, "agentic-engineering"} ==
             Provenance.owner_for_path(ctx.base_dir, "archetypes/coder.toml")

    File.mkdir_p!(Path.join(ctx.base_dir, "identity/archetypes"))
    File.write!(Path.join(ctx.base_dir, "identity/archetypes/coder.toml"), "org edit")

    assert {:kungfu, "agentic-engineering"} ==
             Provenance.owner_for_path(ctx.base_dir, "identity/archetypes/coder.toml")

    assert ["coder"] == Provenance.archetype_names(ctx.base_dir, "agentic-engineering")
  end

  test "receipt ownership supports namespaced bundle paths", ctx do
    receipt = Path.join(ctx.base_dir, "identity/kungfu/agentic-engineering/installed.toml")

    File.write!(
      receipt,
      "name = \"agentic-engineering\"\npaths = [\"kungfu/agentic-engineering/archetypes/pdo.toml\"]\n"
    )

    assert {:kungfu, "agentic-engineering"} ==
             Provenance.owner_for_path(
               ctx.base_dir,
               "identity/kungfu/agentic-engineering/archetypes/pdo.toml"
             )

    assert ["pdo"] == Provenance.archetype_names(ctx.base_dir, "agentic-engineering")
  end

  test "duplicate receipt claims are reported instead of guessed", ctx do
    second = Path.join(ctx.base_dir, "identity/kungfu/other/installed.toml")
    File.mkdir_p!(Path.dirname(second))

    File.write!(
      Path.join(ctx.base_dir, "identity/kungfu/agentic-engineering/installed.toml"),
      "name = \"agentic-engineering\"\npaths = [\"archetypes/coder.toml\"]\n"
    )

    File.write!(second, "name = \"other\"\npaths = [\"archetypes/coder.toml\"]\n")

    assert_raise ArgumentError, ~r/agentic-engineering, other/, fn ->
      Provenance.owner_for_path(ctx.base_dir, "archetypes/coder.toml")
    end
  end

  describe "owners_for_paths_at_revision/3" do
    test "a claim resolves before a later receipt path that cannot normalize", ctx do
      coder = "archetypes/coder.toml"

      revision =
        commit_receipts!(ctx.identity_dir, %{
          "agentic-engineering" => receipt("agentic-engineering", [coder, ""])
        })

      assert [{:kungfu, "agentic-engineering"}] == owners_at(ctx, [coder], revision)

      assert_raise FunctionClauseError, fn ->
        owners_at(ctx, ["archetypes/support.toml"], revision)
      end

      broken = Path.join(ctx.identity_dir, "kungfu/broken/installed.toml")
      File.mkdir_p!(Path.dirname(broken))
      File.write!(broken, "name = \"broken\"\npaths = [1]\n")
      broken_revision = commit!(ctx.identity_dir)

      assert [] == owners_at(ctx, [], broken_revision)

      error = assert_raise ArgumentError, fn -> owners_at(ctx, [coder], broken_revision) end
      assert error.message =~ ~r/^kungfu\/broken\/installed\.toml: invalid kungfu receipt/

      assert [{:kungfu, "agentic-engineering"}] == owners_at(ctx, [coder], revision)
    end

    test "duplicate owners surface before a later path's normalize error", ctx do
      coder = "archetypes/coder.toml"
      support = "archetypes/support.toml"

      revision =
        commit_receipts!(ctx.identity_dir, %{
          "agentic-engineering" => receipt("agentic-engineering", [coder]),
          "other" => receipt("other", [coder, ""])
        })

      error = assert_raise ArgumentError, fn -> owners_at(ctx, [coder, support], revision) end
      assert error.message =~ "identity path #{coder} is claimed by multiple kungfu receipts"
      assert error.message =~ ~r/receipts: agentic-engineering, other$/

      assert_raise FunctionClauseError, fn -> owners_at(ctx, [support, coder], revision) end
    end

    test "repeated equivalent claims resolve to one owner", ctx do
      revision =
        commit_receipts!(ctx.identity_dir, %{
          "agentic-engineering" =>
            receipt("agentic-engineering", [
              "archetypes/coder.toml",
              "identity/archetypes/coder.toml",
              "archetypes\\coder.toml",
              ""
            ]),
          "mirror" => receipt("agentic-engineering", ["identity/archetypes/coder.toml"])
        })

      paths = ["identity/archetypes/coder.toml", "archetypes/coder.toml"]

      assert [{:kungfu, "agentic-engineering"}, {:kungfu, "agentic-engineering"}] ==
               owners_at(ctx, paths, revision)
    end

    test "dirty, untracked and missing receipts do not change a revision", ctx do
      coder = "archetypes/coder.toml"
      reviewer = "archetypes/reviewer.toml"

      revision =
        commit_receipts!(ctx.identity_dir, %{
          "agentic-engineering" => receipt("agentic-engineering", [coder, reviewer, ""]),
          "retired" => receipt("retired", [coder])
        })

      # Dirty: the committed receipt is rewritten in the working tree.
      File.write!(
        Path.join(ctx.identity_dir, "kungfu/agentic-engineering/installed.toml"),
        receipt("edited", [reviewer])
      )

      # Missing: a committed receipt is gone from the working tree.
      File.rm!(Path.join(ctx.identity_dir, "kungfu/retired/installed.toml"))

      # Untracked: a receipt that was never committed claims both paths.
      untracked = Path.join(ctx.identity_dir, "kungfu/aaa-untracked/installed.toml")
      File.mkdir_p!(Path.dirname(untracked))
      File.write!(untracked, receipt("untracked", [reviewer, coder]))

      working_tree_owner = fn -> Provenance.owner_for_path(ctx.base_dir, reviewer) end
      error = assert_raise ArgumentError, working_tree_owner
      assert error.message =~ ~r/receipts: edited, untracked$/

      assert [{:kungfu, "agentic-engineering"}] == owners_at(ctx, [reviewer], revision)

      error = assert_raise ArgumentError, fn -> owners_at(ctx, [coder], revision) end
      assert error.message =~ "identity path #{coder} is claimed by multiple kungfu receipts"
      assert error.message =~ ~r/receipts: agentic-engineering, retired$/
    end
  end

  defp owners_at(ctx, paths, revision),
    do: Provenance.owners_for_paths_at_revision(ctx.base_dir, paths, revision)

  defp receipt(name, paths) do
    "name = #{inspect(name)}\npaths = [#{Enum.map_join(paths, ", ", &inspect/1)}]\n"
  end

  defp commit_receipts!(identity_dir, receipts) do
    git!(identity_dir, ["init", "-q"])

    for {dir, body} <- receipts do
      path = Path.join(identity_dir, "kungfu/#{dir}/installed.toml")
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, body)
    end

    commit!(identity_dir)
  end

  defp commit!(identity_dir) do
    git!(identity_dir, ["add", "-A"])

    git!(identity_dir, [
      "-c",
      "user.name=Provenance Test",
      "-c",
      "user.email=test@tightbeam.invalid",
      "-c",
      "commit.gpgsign=false",
      "commit",
      "-q",
      "-m",
      "receipts"
    ])

    git!(identity_dir, ["rev-parse", "HEAD"])
  end

  defp git!(dir, args) do
    case System.cmd("git", args, cd: dir, stderr_to_stdout: true) do
      {output, 0} -> String.trim(output)
      {output, status} -> flunk("git #{Enum.join(args, " ")} failed (#{status}): #{output}")
    end
  end
end
