defmodule Tightbeam.E2E.OrdinaryUserPermissionsTest do
  use Tightbeam.E2E.Case, area: "ordinary-user-permissions", harnesses: ["codex"]

  alias Tightbeam.ClientE2E.SimClient

  test "ordinary users read their own history and cannot administer identity or devices",
       context do
    ctx = journey_ctx(context)
    admin = ctx.client
    assert admin.is_admin
    reader = enroll(ctx, "fixture-reader")
    owner = enroll(ctx, "fixture-owner")

    check_history(ctx, reader, owner)
    check_identity(ctx, reader)
    check_approval(ctx, reader, owner)
  end

  defp check_history(ctx, reader, owner) do
    {:ok, own_key} = SimClient.seed_main(ctx.host, ctx.port, reader.token)
    {:ok, other_key} = SimClient.seed_main(ctx.host, ctx.port, owner.token)
    assert own_key != other_key
    assert {:ok, _} = SimClient.history(reader, own_key)

    # Use the same human post as the shared Chat journey. History below is
    # read with each person's paired device.
    content = "Permission fixture message"
    {:ok, _, id} = SimClient.post(%{owner | cli_token: ctx.client.cli_token}, other_key, content)

    path = "/api/sessions/#{URI.encode(other_key, &URI.char_unreserved?/1)}/messages"

    protected = fn ->
      assert {200, %{"resource" => "transcript messages", "items" => history}} =
               SimClient.get(owner, path)

      message = Enum.find(history, &(&1["clientMessageId"] == id))
      assert message["content"] == content
      Map.take(message, ~w(id seq sessionKey role content sender deviceId clientMessageId))
    end

    before = protected.()

    assert {404, %{"resource" => "transcript messages", "error" => %{"code" => "not_found"}}} =
             SimClient.get(reader, path)

    assert protected.() == before
  end

  defp check_identity(ctx, reader) do
    fixture = Path.join(ctx.sandbox.tmp, "fixture-guidance.md")
    edit = ["identity", "edit", "--guidance", "fixture-policy", "--file", fixture]
    status = fn -> ok!(ctx, ctx.client, ["identity", "status"])["liveRevision"] end
    File.write!(fixture, "First fixture revision.\n")
    ok!(ctx, ctx.client, edit)
    before = status.()
    assert is_binary(before) and before != ""

    File.write!(fixture, "Second fixture revision.\n")
    assert_admin_refusal(ctx, reader, edit)
    assert status.() == before
    assert ok!(ctx, reader, ["user-accounts"])["userId"] == reader.user_id
  end

  defp check_approval(ctx, reader, owner) do
    pending = [device_id: "fixture-additional-device", claimed_name: owner.user_id]
    assert {:error, "pair_pending"} = SimClient.pair(ctx.host, ctx.port, pending)

    assert {403, %{"error" => %{"code" => "forbidden", "message" => "admin required"}}} =
             approve_device(ctx, reader, pending[:device_id])

    assert {:error, "pair_pending"} = SimClient.pair(ctx.host, ctx.port, pending)

    # The reader's own approved device still works.
    assert {200, %{"streams" => streams}} = SimClient.get(reader, "/api/streams")
    assert Enum.any?(streams)
  end

  defp enroll(ctx, user) do
    device = user <> "-device"
    opts = [device_id: device, claimed_name: user]
    assert {:error, "pair_pending"} = SimClient.pair(ctx.host, ctx.port, opts)
    assert {200, _} = approve_device(ctx, ctx.client, device)
    {:ok, %{token: token, user_id: ^user}} = SimClient.pair(ctx.host, ctx.port, opts)
    {:ok, client} = SimClient.connect(ctx.host, ctx.port, token, device_id: device)
    on_exit(fn -> SimClient.disconnect(client) end)
    assert client.user_id == user
    refute client.is_admin
    client
  end

  defp approve_device(ctx, actor, device_id) do
    SimClient.post_json_as(actor, ctx.client.cli_token, "/agent/dispatch", %{
      "verb" => "approve-device",
      "asUser" => actor.user_id,
      "params" => %{"deviceId" => device_id}
    })
  end

  defp assert_admin_refusal(ctx, actor, args) do
    {output, status} = cli(ctx, actor, args)
    assert status != 0, "#{hd(args)} unexpectedly succeeded"
    assert output =~ "forbidden"
    assert output =~ "admin required"
  end

  defp ok!(ctx, actor, args) do
    {output, status} = cli(ctx, actor, args)
    assert status == 0, "#{hd(args)} failed (exit #{status}): #{output}"
    JSON.decode!(output)
  end

  defp cli(ctx, actor, args) do
    System.cmd(Path.join(ctx.base_dir, "bin/tightbeam"), args ++ ["--as-user", actor.user_id],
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
