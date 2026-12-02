defmodule Tightbeam.Conformance.LegacyGatewayCaptureTest do
  use Tightbeam.TestCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Tightbeam.{DB, Schema}
  alias Tightbeam.Wire.Router

  test "captures the pinned legacy /harnesses response bytes" do
    db = :legacy_conformance_capture_db
    start_supervised!({DB, path: ":memory:", name: db})
    :ok = Schema.ensure_all(db)

    opts = [db: db, cli_token: "conformance-cli-token", handlers: %{}, model_catalog: %{}]

    response =
      conn(:get, "/harnesses")
      |> put_req_header("authorization", "Bearer conformance-cli-token")
      |> put_req_header("x-tightbeam-cli-version", Tightbeam.CliCompatibility.required_version())
      |> Router.call(Router.init(opts))

    assert response.status == 200
    rows = JSON.decode!(response.resp_body)
    assert rows != []
    assert Enum.all?(rows, &(not Map.has_key?(&1, "providers") and not Map.has_key?(&1, "satellite")))

    File.write!(System.fetch_env!("LEGACY_HARNESSES_CAPTURE_PATH"), response.resp_body)
  end
end
