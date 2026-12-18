defmodule Tightbeam.AttachmentDeliveryTest do
  use Tightbeam.TestCase, async: false

  import ExUnit.CaptureLog

  alias Tightbeam.{Assets, AttachmentDelivery, DB}

  @moduletag :tmp_dir
  @session %{session_key: "fixture-session", harness: :claude}
  @owner "fixture-owner"

  setup do
    %{db: start_supervised!({DB, path: ":memory:", name: nil})}
  end

  test "assessment retains the safe category for a nested SQLite prepare error", ctx do
    log =
      capture_log(fn ->
        assert {:error,
                %{
                  code: "assessment-unavailable",
                  message: "Attachment delivery could not be confirmed."
                }} = assess(ctx, "private-asset-id")
      end)

    assert log =~ "Attachment delivery assessment failed: MatchError: no such table"
    refute log =~ "no such table:"
    refute log =~ "private-asset-id"
    refute log =~ "assets"
  end

  test "unexpected stat failure keeps unknown assessment and the stored size decision", ctx do
    asset_id = insert_asset(ctx)
    parent = Path.join(ctx.tmp_dir, "assets")
    File.write!(parent, "private-parent-fixture")
    assert {:error, :enotdir} = File.stat(Assets.file_path(ctx.tmp_dir, asset_id))

    log =
      capture_log(fn ->
        assert {:ok, %{attachments: [%{assessment: "unknown", reason: %{code: code}}]}} =
                 assess(ctx, asset_id)

        assert code == "assessment-unavailable"
        assert :ok = validate(ctx, asset_id)

        size = AttachmentDelivery.max_deliverable_bytes() + 1
        assert :ok = DB.execute(ctx.db, "UPDATE assets SET size = #{size}")
        assert {:over_limit, [^asset_id]} = validate(ctx, asset_id)
      end)

    assert log =~ "Attachment size check failed (enotdir)"
    assert log =~ "Attachment source verification failed (enotdir)"
    refute log =~ parent
    refute log =~ asset_id
    refute log =~ "private-parent-fixture"
  end

  test "expected missing files keep the stored size and missing reply quietly", ctx do
    asset_id = insert_asset(ctx)
    assert {:error, :enoent} = File.stat(Assets.file_path(ctx.tmp_dir, asset_id))

    log =
      capture_log(fn ->
        assert {:ok, %{attachments: [%{assessment: "will-not-deliver", reason: %{code: code}}]}} =
                 assess(ctx, asset_id)

        assert code == "attachment-unavailable"
        assert :ok = validate(ctx, asset_id)
      end)

    refute log =~ "Attachment size check failed"
    refute log =~ "Attachment source verification failed"
  end

  defp insert_asset(ctx) do
    assert :ok = Assets.ensure_schema(ctx.db)
    asset = Assets.put(ctx.db, ctx.tmp_dir, @owner, "application/zip", "fixture.zip", "bytes")
    File.rm!(Assets.file_path(ctx.tmp_dir, asset.asset_id))
    File.rmdir!(Path.join(ctx.tmp_dir, "assets"))
    asset.asset_id
  end

  defp assess(ctx, asset_id) do
    AttachmentDelivery.assess(ctx.db, ctx.tmp_dir, @owner, @session, "fixture-post", [asset_id])
  end

  defp validate(ctx, asset_id) do
    AttachmentDelivery.validate_post(ctx.db, ctx.tmp_dir, @owner, [%{"assetId" => asset_id}])
  end
end
