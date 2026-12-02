defmodule Tightbeam.Conformance.GatewayCaptureTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{DB, Devices, Gateway, Identity, Projection, Schema, StateResources}
  alias Tightbeam.Firehose.{Hub, Publisher}
  alias Tightbeam.Wire.Router

  setup do
    base_dir = Path.join(System.tmp_dir!(), "tb-conformance-#{System.unique_integer([:positive])}")
    File.mkdir_p!(base_dir)
    :initialized = Identity.init!(base_dir)
    Tightbeam.Archetypes.load!(base_dir)

    db = :conformance_capture_db
    start_supervised!({DB, path: ":memory:", name: db})
    start_supervised!({Hub, name: Hub})
    :ok = Schema.ensure_all(db)

    {:paired, device} =
      Devices.pair(db, %{device_id: "fixture-device", claimed_name: "Fixture", platform: nil, model: nil})

    session = Tightbeam.TestCase.ensure_main_session(db, device.user_id)

    opts = [
      db: db,
      base_dir: base_dir,
      handlers: %{},
      cli_token: "conformance-cli-token",
      firehose_hub: Hub,
      model_catalog: %{},
      session_status: &Gateway.session_status(&1, db)
    ]

    on_exit(fn -> File.rm_rf!(base_dir) end)
    %{db: db, opts: opts, device: device, session: session}
  end

  test "exports synthetic Gateway REST and Firehose rows for pinned clients", ctx do
    overlay = System.fetch_env!("CONFORMANCE_OVERLAY_PATH") |> File.read!() |> JSON.decode!()
    {:ok, _started} = Application.ensure_all_started(:inets)
    bandit =
      start_supervised!(
        {Bandit,
         plug: {Router, Router.init(ctx.opts)}, port: 0, ip: {127, 0, 0, 1}, startup_log: false}
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(bandit)
    session_key = ctx.session.session_key
    {:ok, []} = DB.query(ctx.db, "UPDATE sessions SET harness=?, provider=? WHERE sessionKey=?", [
      "Archive.Adapter+7", "Archive.Provider/1", session_key
    ])

    session_detail = get(ctx, port, "/api/sessions/#{URI.encode(session_key, &URI.char_unreserved?/1)}")
    session_status = get(ctx, port, "/api/session-status?sessionKey=" <> URI.encode_www_form(session_key))
    session_item = JSON.decode!(session_detail.resp_body)["item"]
    session_event =
      Publisher.committed_notice("session.updated", StateResources.query_session(ctx.db, session_key), %{})
      |> Map.merge(%{"type" => "change", "schemaVersion" => 2, "subscriptionId" => "conformance", "seq" => 1})
      |> Publisher.encode_wire_notice(%{})
      |> JSON.decode!()

    messages =
      for {row, seq} <- Enum.with_index(overlay["retainedAssistantRows"], 2) do
        harness = row["harness"]
        model = row["model"]
        override = Enum.find(overlay["explicitTranscriptProviderOverlays"], fn item ->
          item["harness"] == harness and item["model"] == model
        end)
        expected_rest_provider = row["expectedProvider"]
        expected_provider = if override, do: override["provider"], else: expected_rest_provider
        {:appended, input} = Projection.append(ctx.db, %{session_key: session_key, role: "user", content: "Fixture input"})
        {:ok, []} = DB.query(ctx.db, "INSERT INTO turns(sessionKey,messageId,origin,prompt,harness,model,status,createdAt) VALUES (?, ?, 'process:fixture', 'Fixture input', ?, ?, 'delivered', 1000)", [session_key, input.id, harness, model])
        {:appended, reply} = Projection.append(ctx.db, %{session_key: session_key, role: "assistant", content: "Fixture reply", reply_to_message_id: input.id})
        row = StateResources.query_message(ctx.db, reply.id)
        row = if override, do: Map.put(row, :provider, expected_provider), else: row
        item = StateResources.message(row)
        notice =
          Publisher.committed_notice("message.created", row, %{})
          |> Map.merge(%{"type" => "change", "schemaVersion" => 2, "subscriptionId" => "conformance", "seq" => seq})
          |> Publisher.encode_wire_notice(%{})
          |> JSON.decode!()
        assert item["provider"] == expected_provider
        %{item: item, firehose: notice, expectedProvider: expected_provider, expectedRestProvider: expected_rest_provider}
      end

    page = get(ctx, port, "/api/sessions/#{URI.encode(session_key, &URI.char_unreserved?/1)}/messages?limit=50&tail=true")
    harnesses = get(ctx, port, "/harnesses", ctx.opts[:cli_token])

    assert session_detail.status == 200
    assert session_status.status == 200
    assert page.status == 200
    assert harnesses.status == 200
    assert session_item["harness"] == "Archive.Adapter+7"
    assert session_item["provider"] == "Archive.Provider/1"

    capture = %{
      session: session_item,
      sessionStatus: JSON.decode!(session_status.resp_body),
      sessionFirehose: session_event,
      transcriptPage: JSON.decode!(page.resp_body),
      messages: messages,
      fixtureOverlaySha256: "fb74e43ccb2cc500222ae45215a7f953570a2e7eba61586e8365830493e8d1ab",
      harnessesRaw: harnesses.resp_body
    }

    output = System.fetch_env!("CONFORMANCE_CAPTURE_PATH")
    File.write!(output, JSON.encode!(capture))
    assert File.stat!(output).size > 0
  end

  defp get(ctx, port, path, token \\ nil) do
    url = String.to_charlist("http://127.0.0.1:#{port}#{path}")
    headers = [
      {~c"authorization", String.to_charlist("Bearer #{token || ctx.device.token}")},
      {~c"x-tightbeam-cli-version", ~c"0.1.17"}
    ]
    {:ok, {{_version, status, _reason}, _headers, body}} =
      :httpc.request(:get, {url, headers}, [timeout: 5_000], body_format: :binary)
    %{status: status, resp_body: body}
  end
end
