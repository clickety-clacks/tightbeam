defmodule Tightbeam.HarklightListenerDiagnosticsTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.HarklightFeedCustody

  defmodule LogSignal do
    def log(%{msg: {:string, message}, meta: %{pid: pid}}, %{config: %{test: pid}}) do
      send(pid, {:diagnostic, IO.chardata_to_string(message)})
    end

    def log(_event, _config), do: :ok
  end

  setup do
    handler = __MODULE__
    :ok = :logger.add_handler(handler, LogSignal, %{level: :warning, config: %{test: self()}})
    on_exit(fn -> :logger.remove_handler(handler) end)
  end

  @tag :tmp_dir
  test "malformed stored custody retains its decoder class without the journal bytes", %{
    tmp_dir: directory
  } do
    handle = "private-custody-handle"
    canary = "private-custody-bytes"
    File.write!(intent_path(directory, handle), canary)

    assert {:error, :invalid_feed_custody} = HarklightFeedCustody.pending(directory, handle)
    assert_receive {:diagnostic, "Harklight feed custody decode failed (ArgumentError)"}
  end

  @tag :tmp_dir
  test "failed custody cleanup reports only its class and keeps the original evidence", %{
    tmp_dir: directory
  } do
    handle = "private-custody-handle"
    evidence = {"private-custody-evidence", 123, true}
    intent = intent_path(directory, handle)
    temporary = intent <> ".tmp"
    File.mkdir!(temporary)
    assert {:error, cleanup_class} = File.rm(temporary)
    on_exit(fn -> HarklightFeedCustody.forget(directory, handle) end)

    HarklightFeedCustody.remember(directory, handle, evidence)
    assert :ok = HarklightFeedCustody.retry_write(directory, handle)

    expected = "Harklight feed custody temporary cleanup failed (#{cleanup_class})"
    assert_receive {:diagnostic, ^expected}
    assert {:ok, ^evidence} = HarklightFeedCustody.pending(directory, handle)
    refute File.exists?(intent)
  end

  defp intent_path(directory, handle) do
    key = :crypto.hash(:sha256, handle) |> Base.encode16(case: :lower)
    Path.join(directory, key <> ".intent")
  end
end
