defmodule Tightbeam.E2E.ToplinesUnicodeTest do
  use Tightbeam.E2E.Case, area: "toplines-unicode", legs: :none

  alias Tightbeam.ClientE2E.{LegGateway, SimClient}
  alias Tightbeam.E2E

  test "packaged Toplines commands store canonical titles and enforce the Unicode scalar limit" do
    config = E2E.config()
    dir = Path.join([config.run_root, "tests", "toplines-unicode"])
    base = Path.join(dir, "base")
    home = Path.join(dir, "home")
    tmp = Path.join(dir, "tmp")
    for path <- [Path.join(base, "bin"), home, tmp], do: File.mkdir_p!(path)

    cli = Path.join(base, "bin/tightbeam")
    File.cp!(Path.join(config.package.dir, "bin/tightbeam"), cli)
    env = [{"HOME", home}, {"TMPDIR", tmp}]
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :ok = :gen_tcp.close(socket)

    # Booting the packaged gateway loads its SQLite extension into its database connections.
    opts = [package_dir: config.package.dir, repo_root: dir, env: env, boot_timeout_ms: 180_000]
    gateway = LegGateway.boot!(base, port, opts)
    on_exit(fn -> assert :ok == LegGateway.teardown(gateway) end)
    {:ok, %{user_id: user}} = SimClient.pair("127.0.0.1", port, device_id: "unicode-fixture")

    run = fn args ->
      System.cmd(cli, args ++ ["--as-user", user],
        cd: dir,
        env: [{"TIGHTBEAM_BASE_DIR", base} | env],
        stderr_to_stdout: true
      )
    end

    create = ["topline-create", "--title", "\u3000Cafe\u0301\u00A0", "--key", "create"]
    assert {created, 0} = run.(create)
    assert %{"topline" => %{"id" => id, "title" => "Café"}} = JSON.decode!(created)

    # Each flag consists of two supplementary-plane scalars in one grapheme.
    limit = String.duplicate("🇨🇦", 1_000)
    update = fn title, key ->
      run.(["topline-update", id, "--title", title, "--reason", "Rename", "--key", key])
    end

    assert {updated, 0} = update.(limit, "at-limit")
    assert %{"topline" => %{"title" => ^limit}} = JSON.decode!(updated)

    {refusal, status} = update.(limit <> "x", "over-limit")
    assert status != 0
    assert refusal =~ "invalid_message"

    assert {readback, 0} = run.(["topline", id])
    assert %{"topline" => %{"id" => ^id, "title" => ^limit}} = JSON.decode!(readback)
  end
end
