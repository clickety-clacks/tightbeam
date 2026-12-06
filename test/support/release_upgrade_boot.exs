alias Tightbeam.LiveBaseAdmission

[payload, base, expected_stamp] = System.argv()
^payload = Path.expand(Application.app_dir(:tightbeam))
base = LiveBaseAdmission.canonical!(base)
Application.put_env(:tightbeam, :autostart, true)
Application.put_env(:tightbeam, :base_dir, base)
Application.put_env(:tightbeam, :cwd, base)
Application.put_env(:tightbeam, :local_host_name, "fixture")
Application.put_env(:tightbeam, :port, 0)
Application.put_env(:tightbeam, :loopback_only, true)
Application.put_env(:tightbeam, :fixture_harness, true)
Application.put_env(:tightbeam, :default_harness, :fixture)
Application.put_env(:tightbeam, :default_model, Tightbeam.Model.new("fixture-model"))
Application.put_env(:tightbeam, :drain_timeout_ms, 1_000)

# A SQL export has no build-owner marker. Supply the usual exact transition
# for this disposable base from the independently observed checkout identity.
if expected_stamp != "" and not File.exists?(Path.join(base, "build-owner.json")) do
  %{identity: target} =
    LiveBaseAdmission.prepare!(base <> "-unpopulated", payload_root: payload)

  transition =
    JSON.encode!(%{
      "base" => base,
      "source" => "unmarked",
      "target" => target,
      "expectedSchema" => expected_stamp
    })

  Application.put_env(:tightbeam, :live_base_guard, transition: transition)
end

if System.get_env("TB_UPGRADE_INTERRUPT") == "1" do
  Application.put_env(:tightbeam, :provider_schema_checkpoint, fn ->
    IO.puts("UPGRADE_TRANSACTION_OPEN #{System.pid()}")

    receive do
      :finish -> :ok
    end
  end)
end

production = Config.Reader.read!("config/config.exs", env: :prod)[:tightbeam]
runtime = Config.Reader.read!("config/runtime.exs", env: :prod)[:tightbeam] || []
config = Keyword.merge(production, runtime)

case System.get_env("TB_UPGRADE_ACCOUNTS") do
  nil ->
    case Keyword.fetch(config, :provider_accounts_enabled) do
      {:ok, enabled?} -> Application.put_env(:tightbeam, :provider_accounts_enabled, enabled?)
      :error -> Application.delete_env(:tightbeam, :provider_accounts_enabled)
    end

  override ->
    Application.put_env(:tightbeam, :provider_accounts_enabled, override == "1")
end

case Keyword.fetch(config, :subtree_rules) do
  {:ok, enabled?} -> Application.put_env(:tightbeam, :subtree_rules, enabled?)
  :error -> Application.delete_env(:tightbeam, :subtree_rules)
end

{:ok, _} = Application.ensure_all_started(:tightbeam)
probe = System.get_env("TB_UPGRADE_SUBTREE_PROBE")
owner = "subtree-upgrade-fixture"
holder = "subtree-upgrade-holder"
role = "subtree-upgrade"

if probe == "set" do
  {:ok, []} =
    Tightbeam.DB.query(
      Tightbeam.DB,
      "INSERT INTO users(userId,isAdmin,createdAt) VALUES(?1,0,1)",
      [owner]
    )

  {:ok, []} =
    Tightbeam.DB.query(
      Tightbeam.DB,
      """
      INSERT INTO sessions(sessionKey,displayName,ownerUserId,origin,archetype,harness,provider,model,createdAt,updatedAt)
      VALUES(?1,?1,?2,?3,'default','claude','anthropic','fixture-model',1,1)
      """,
      [holder, owner, "user:#{owner}"]
    )

  %{name: ^role} = Tightbeam.Roles.create!(Tightbeam.DB, role, owner, holder)

  toml = """
  [[rule]]
  name = "on-start"
  verb = "work-item-close"
  text = "Example refusal"
  deny_when = [{ fact = "caller.origin_class", op = "eq", value = "agent" }]
  """

  %{rules: [%{name: "on-start"}]} =
    Tightbeam.SavedRules.command(Tightbeam.DB, "rule-set", %{
      principal: {:session, holder},
      params: %{role: role, toml: toml}
    })
end

if probe in ["set", "show"] do
  %{rules: [%{name: "on-start"}]} =
    Tightbeam.SavedRules.command(Tightbeam.DB, "rule-show", %{params: %{role: role}})
end

unless Tightbeam.FeatureFlags.subtree_rules?() do
  %{code: "feature_disabled"} =
    Tightbeam.SavedRules.command(Tightbeam.DB, "rule-show", %{params: %{role: role}})
end

if check = System.get_env("TB_UPGRADE_CHECK") do
  Code.require_file(check)
end

IO.puts("UPGRADE_READY")
:ok = Application.stop(:tightbeam)
IO.puts("UPGRADE_SUBTREE_RULES #{Tightbeam.FeatureFlags.subtree_rules?()}")
if probe in ["set", "show"], do: IO.puts("UPGRADE_SUBTREE_SAVED on-start")
