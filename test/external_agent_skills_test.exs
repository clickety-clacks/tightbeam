defmodule Tightbeam.ExternalAgentSkillsTest do
  use ExUnit.Case, async: true

  @cli_name "tightbeam-cli"
  @operator_name "tightbeam-operator"

  @cli_commands [
    {"--help", ["--help"]},
    {"list", ["list", "--help"]},
    {"assignments", ["assignments", "--help"]},
    {"work-item-get", ["work-item-get", "--help"]},
    {"work-item-trace", ["work-item-trace", "--help"]},
    {"attests", ["attests", "--help"]},
    {"attest", ["attest", "--help"]},
    {"artifacts", ["artifacts", "--help"]},
    {"artifact-record", ["artifact-record", "--help"]},
    {"wake", ["wake", "--help"]},
    {"operator-ask", ["operator-ask", "--help"]},
    {"decision-requests", ["decision-requests", "--help"]}
  ]

  test "every shipped external skill names only commands and flags the compiled CLI has" do
    {help, 0} = System.cmd(release_cli(), ["--help"], stderr_to_stdout: true)

    for name <- shipped_skill_names() do
      bytes = skill_bytes(name)

      commands =
        Regex.scan(~r/\btightbeam ([a-z][a-z-]*)/, bytes, capture: :all_but_first)
        |> List.flatten()
        |> Enum.uniq()

      assert commands != []

      for command <- commands do
        {output, status} = System.cmd(release_cli(), [command, "--help"], stderr_to_stdout: true)

        assert status == 0,
               "#{name} names `tightbeam #{command}`, which the CLI refuses: #{output}"
      end

      for flag <- Regex.scan(~r/(?<![\w-])--[a-z][a-z-]*/, bytes) |> List.flatten() |> Enum.uniq() do
        assert help =~ flag, "#{name} names #{flag}, which `tightbeam --help` does not document"
      end
    end
  end

  test "every shipped external skill is written for this release and names no record" do
    assert shipped_skill_names() == [@cli_name, @operator_name]

    version = Mix.Project.config()[:version]

    for name <- shipped_skill_names() do
      assert skill_bytes(name) =~ "\nWritten for Tightbeam #{version}. "
    end

    {output, status} = System.cmd("python3", [verify_script()], stderr_to_stdout: true)
    assert status == 0, output
    assert output =~ "written for #{version}"
  end

  @tag :tmp_dir
  test "the release gate refuses a stale stamp and a record identifier", %{tmp_dir: root} do
    File.mkdir_p!(Path.join(root, "cli/src"))
    File.mkdir_p!(Path.join(root, "priv/skills/tightbeam-cli"))
    File.write!(Path.join(root, "cli/Cargo.toml"), ~s([package]\nversion = "9.9.9"\n))

    File.write!(
      Path.join(root, "cli/src/skills.rs"),
      ~s[include_str!("../../priv/skills/tightbeam-cli/SKILL.md")]
    )

    File.write!(
      Path.join(root, "priv/skills/tightbeam-cli/SKILL.md"),
      "---\nname: tightbeam-cli\n---\n\nWritten for Tightbeam 9.9.8. Read wi_0123abcd first.\n"
    )

    {output, status} = System.cmd("python3", [verify_script(), root], stderr_to_stdout: true)
    assert status == 1
    assert output =~ "written for 9.9.8 but this release is 9.9.9"
    assert output =~ "record identifier wi_0123abcd"
  end

  test "the CLI edition names commands that the compiled CLI accepts exactly" do
    for {_name, argv} <- @cli_commands do
      {output, status} = System.cmd(release_cli(), argv, stderr_to_stdout: true)
      assert status == 0, "compiled CLI refused #{Enum.join(argv, " ")}: #{output}"
    end

    # Agent questions are now supported, but do not replace operator decisions
    # in this external-agent workflow. Help must work; an incomplete ask must
    # still refuse before dispatch.
    {help, status} =
      System.cmd(release_cli(), ["ask", "--help"], stderr_to_stdout: true)

    assert status == 0
    assert help =~ "ask (--session"

    {invalid, status} = System.cmd(release_cli(), ["ask"], stderr_to_stdout: true)
    assert status != 0
    assert invalid =~ "usage: tightbeam ask"
  end

  defp skill_bytes(name), do: name |> skill_path() |> File.read!()

  defp shipped_skill_names do
    ~r{include_str!\("\.\./\.\./priv/skills/([a-z0-9-]+)/SKILL\.md"\)}
    |> Regex.scan(File.read!(Path.join(repo_root(), "cli/src/skills.rs")),
      capture: :all_but_first
    )
    |> List.flatten()
  end

  defp verify_script, do: Path.join(repo_root(), "scripts/verify_external_skills.py")
  defp skill_path(name), do: Application.app_dir(:tightbeam, "priv/skills/#{name}/SKILL.md")
  defp release_cli, do: Path.join(repo_root(), "cli/target/release/tightbeam")
  defp repo_root, do: Path.expand("..", __DIR__)
end
