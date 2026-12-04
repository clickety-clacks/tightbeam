defmodule Tightbeam.RuntimeConfigTest do
  use Tightbeam.TestCase, async: false

  @runtime_env %{
    "TIGHTBEAM_BASE_DIR" => "/tmp/tightbeam-runtime-poison",
    "TIGHTBEAM_LIVE_BASE_TRANSITION" =>
      ~s({"base":"/tmp/tightbeam-runtime-poison","expectedSchema":"legacy018","source":"unmarked","target":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}),
    "TIGHTBEAM_PORT" => "4321",
    "TIGHTBEAM_CWD" => "/tmp/tightbeam-runtime-cwd",
    "TIGHTBEAM_DEFAULT_HARNESS" => "claude",
    "TIGHTBEAM_DEFAULT_MODEL" => "claude-sonnet-5",
    "TIGHTBEAM_DEFAULT_EFFORT" => "high",
    "TIGHTBEAM_DEFAULT_CONTEXT" => "large",
    "TIGHTBEAM_WAKE_TICK_MS" => "not-a-duration",
    "TIGHTBEAM_PROD_LIMIT" => "7",
    "TIGHTBEAM_ESCALATION_DECISION_DEADLINE_MS" => "202",
    "TIGHTBEAM_EFFORT_CHECKIN_HORIZON_MS" => "not-a-duration",
    "TIGHTBEAM_WORK_ITEM_TRIAGE_DEADLINE_MS" => "404",
    "TIGHTBEAM_ADVERTISED_URL" => "ws://runtime-poison:9999",
    "TIGHTBEAM_DRAIN_TIMEOUT_MS" => "505",
    "TIGHTBEAM_DB_CALL_TIMEOUT_MS" => "606",
    "TIGHTBEAM_LOCAL_HOST_NAME" => "runtime-poison-host"
  }

  setup do
    previous = Map.take(System.get_env(), Map.keys(@runtime_env))
    System.put_env(@runtime_env)

    on_exit(fn ->
      Enum.each(Map.keys(@runtime_env), &System.delete_env/1)
      System.put_env(previous)
    end)
  end

  test "test config is immune to exported runtime config variables" do
    assert Config.Reader.read!("config/runtime.exs", env: :test) == []

    assert Application.fetch_env!(:tightbeam, :local_host_name) == "testhost"
    refute Application.fetch_env!(:tightbeam, :base_dir) == @runtime_env["TIGHTBEAM_BASE_DIR"]

    refute Application.get_env(:tightbeam, :advertised_url) ==
             @runtime_env["TIGHTBEAM_ADVERTISED_URL"]
  end

  test "development and production ignore the retired effort horizon and wake tick settings" do
    expected = [
      tightbeam: [
        base_dir: "/tmp/tightbeam-runtime-poison",
        live_base_guard: [
          transition:
            ~s({"base":"/tmp/tightbeam-runtime-poison","expectedSchema":"legacy018","source":"unmarked","target":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"})
        ],
        port: 4321,
        cwd: "/tmp/tightbeam-runtime-cwd",
        default_harness: :claude,
        default_model: %Tightbeam.Model{
          family: "claude-sonnet-5",
          effort: "high",
          context: "large"
        },
        prod_limit: 7,
        escalation_decision_deadline_ms: 202,
        work_item_triage_deadline_ms: 404,
        advertised_url: "ws://runtime-poison:9999",
        drain_timeout_ms: 505,
        db_call_timeout_ms: 606,
        local_host_name: "runtime-poison-host"
      ]
    ]

    development = Config.Reader.read!("config/runtime.exs", env: :dev)
    production = Config.Reader.read!("config/runtime.exs", env: :prod)

    assert development == expected
    assert production == expected
    refute Keyword.has_key?(Keyword.fetch!(development, :tightbeam), :effort_checkin_horizon_ms)
    refute Keyword.has_key?(Keyword.fetch!(production, :tightbeam), :effort_checkin_horizon_ms)
  end

  test "Pi typed turn failures require an explicit runtime opt-in outside test" do
    key = "TIGHTBEAM_PI_TYPED_TURN_FAILURES"
    previous = System.get_env(key)

    on_exit(fn ->
      if previous, do: System.put_env(key, previous), else: System.delete_env(key)
    end)

    System.put_env(key, "0")
    disabled = Config.Reader.read!("config/runtime.exs", env: :prod)
    refute Keyword.has_key?(Keyword.fetch!(disabled, :tightbeam), :pi_typed_turn_failures_enabled)

    System.put_env(key, "1")
    enabled = Config.Reader.read!("config/runtime.exs", env: :prod)
    assert Keyword.fetch!(Keyword.fetch!(enabled, :tightbeam), :pi_typed_turn_failures_enabled)
    assert Config.Reader.read!("config/runtime.exs", env: :test) == []
  end

  test "packaged harness switch context is default-on with a strict runtime opt-out" do
    key = "TIGHTBEAM_HARNESS_SWITCH_CONTEXT_ENABLED"
    previous = System.get_env(key)

    on_exit(fn ->
      if previous, do: System.put_env(key, previous), else: System.delete_env(key)
    end)

    System.delete_env(key)
    defaults = Config.Reader.read!("config/config.exs", env: :prod)
    assert defaults[:tightbeam][:harness_switch_context_enabled] == true
    runtime = Config.Reader.read!("config/runtime.exs", env: :prod)
    refute Keyword.has_key?(runtime[:tightbeam], :harness_switch_context_enabled)

    for {value, expected} <- [{"true", true}, {"false", false}] do
      System.put_env(key, value)
      runtime = Config.Reader.read!("config/runtime.exs", env: :prod)
      assert runtime[:tightbeam][:harness_switch_context_enabled] == expected
    end

    System.put_env(key, "1")

    assert_raise ArgumentError, "#{key} must be true or false", fn ->
      Config.Reader.read!("config/runtime.exs", env: :prod)
    end

    assert Config.Reader.read!("config/runtime.exs", env: :test) == []
  end

  test "packaged provider accounts are default-off with explicit on and off values" do
    key = "TIGHTBEAM_PROVIDER_ACCOUNTS_ENABLED"
    previous = System.get_env(key)

    on_exit(fn ->
      if previous, do: System.put_env(key, previous), else: System.delete_env(key)
    end)

    System.delete_env(key)
    defaults = Config.Reader.read!("config/config.exs", env: :prod)
    assert defaults[:tightbeam][:provider_accounts_enabled] == false
    runtime = Config.Reader.read!("config/runtime.exs", env: :prod)
    refute Keyword.has_key?(runtime[:tightbeam], :provider_accounts_enabled)

    for {value, enabled?} <- [{"0", false}, {"false", false}, {"1", true}, {"true", true}] do
      System.put_env(key, value)
      runtime = Config.Reader.read!("config/runtime.exs", env: :prod)
      assert Keyword.fetch!(runtime[:tightbeam], :provider_accounts_enabled) == enabled?
    end
  end

  test "gateway boot defaults harness switch context on without application config" do
    key = :harness_switch_context_enabled
    previous = Application.fetch_env!(:tightbeam, key)
    on_exit(fn -> Application.put_env(:tightbeam, key, previous) end)
    assert previous == true

    Application.delete_env(:tightbeam, key)

    assert {Tightbeam.Boot, %{harness_switch_context_enabled: true}} =
             List.keyfind(Tightbeam.Application.children(), Tightbeam.Boot, 0)

    Application.put_env(:tightbeam, key, false)

    assert {Tightbeam.Boot, %{harness_switch_context_enabled: false}} =
             List.keyfind(Tightbeam.Application.children(), Tightbeam.Boot, 0)
  end

  test "the removed inactivity reminder has no runtime interval setting" do
    {Tightbeam.Boot, config} =
      Enum.find(Tightbeam.Application.children(), &match?({Tightbeam.Boot, _}, &1))

    refute Map.has_key?(config, :supervision_interval_ms)
    refute Keyword.has_key?(Application.get_all_env(:tightbeam), :supervision_interval_ms)
  end
end
