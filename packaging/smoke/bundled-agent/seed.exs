alias Tightbeam.{Devices, Model, Org, Placement}

root = System.fetch_env!("BUNDLED_PROOF_ROOT")
url = System.fetch_env!("BUNDLED_PROOF_URL")
person = "fixture-person"
key = "agent:bundled-fixture:sender"

{status, _} = Devices.pair(%{device_id: "fixture-device", claimed_name: person,
  platform: nil, model: nil})
true = status in [:paired, :pending]

%{cli_token: token} = Org.create(%{
  session_key: key, display_name: key, owner_user_id: person,
  origin: "user:" <> person, archetype: "default",
  host: Placement.local_host_name(), harness: "claude",
  provider: "anthropic", model: Model.new("fable")
})

directory = Path.join(root, "session")
File.mkdir!(directory)
path = Path.join(directory, ".tightbeam-session")
File.write!(path, JSON.encode!(%{url: url, token: token, sessionKey: key}), [:exclusive])
File.chmod!(path, 0o600)
