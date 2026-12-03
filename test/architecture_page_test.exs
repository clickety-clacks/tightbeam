defmodule Tightbeam.ArchitecturePageTest do
  use Tightbeam.TestCase, async: false

  @page Path.expand("../docs/ARCHITECTURE.md", __DIR__)
  @start "<!-- supervision:start -->"
  @stop "<!-- supervision:end -->"

  @tag :tmp_dir
  test "architecture page shows the production child specs in startup order", %{tmp_dir: tmp} do
    output = Path.join(tmp, "children.md")

    Tightbeam.GuardRuntimeFixture.run!(
      tmp,
      "architecture_children.exs",
      "architecture children rendered",
      args: [output]
    )

    page = File.read!(@page)
    [prefix, section] = String.split(page, @start, parts: 2)
    [_old, suffix] = String.split(section, @stop, parts: 2)
    generated = prefix <> @start <> "\n" <> File.read!(output) <> "\n" <> @stop <> suffix

    if System.get_env("WRITE_ARCHITECTURE_PAGE") == "1" do
      File.write!(@page, generated)
    else
      assert page == generated,
             "Regenerate with WRITE_ARCHITECTURE_PAGE=1 scripts/verify_mix.sh test/architecture_page_test.exs"
    end
  end
end
