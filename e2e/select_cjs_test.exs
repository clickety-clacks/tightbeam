# The select-cjs area: the packaged selector runs when the install root sits
# under a package.json that says "type": "module".
#
# Node reads the nearest package.json above a script to decide how to load an
# extensionless file, so an enclosing package can change how tightbeam-select
# loads. This test copies the packaged selector into an install root under such
# a package.json and runs it the two ways callers do: directly through its
# shebang, and as `node <path>`. It needs no gateway, harness leg or credential.

defmodule Tightbeam.E2E.SelectCjsTest do
  use Tightbeam.E2E.Case, area: "select-cjs", legs: :none

  alias Tightbeam.E2E

  test "the packaged selector runs from an install root under a type:module package.json" do
    config = E2E.config()

    dir =
      Path.join([config.run_root, "tests", "t#{System.unique_integer([:positive, :monotonic])}"])

    root = Path.join(dir, "installation")
    bin = Path.join(root, "builds/sha256-fixture/tightbeam/bin")
    File.mkdir_p!(bin)
    # The one condition under test.
    File.write!(Path.join(dir, "package.json"), ~s({"type": "module"}\n))

    # Copy what the package ships under the selector's name, whatever files
    # that is, so the check follows the package.
    shipped = Path.wildcard(Path.join(config.package.dir, "bin/tightbeam-select*"))
    assert shipped != [], "the package ships no tightbeam-select"

    for file <- shipped do
      target = Path.join(bin, Path.basename(file))
      File.cp!(file, target)
      File.chmod!(target, 0o755)
    end

    selector = Path.join(bin, "tightbeam-select")
    node = System.find_executable("node") || flunk("Node.js is required")
    args = ["select", "--root", root, "--build", "sha256-absent"]

    runs = [{"directly", selector, args}, {"through node", node, [selector | args]}]

    for {how, cmd, argv} <- runs do
      {out, code} = System.cmd(cmd, argv, stderr_to_stdout: true, cd: dir)

      refute out =~ "require is not defined",
             "the selector was loaded as an ES module (#{how}): #{out}"

      # A selector that loaded refuses the missing build in its own words.
      assert code == 1 and String.starts_with?(out, "tightbeam-select:"),
             "the selector did not run to its own refusal (#{how}, exit #{code}): #{out}"
    end
  end
end
