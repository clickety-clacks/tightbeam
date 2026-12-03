import ExUnit.Assertions
alias Tightbeam.{DB, Devices}

enabled? =
  case System.fetch_env!("TB_UPGRADE_EXPECT_CAPACITY") do
    "true" -> true
    "false" -> false
  end

assert is_pid(Process.whereis(Tightbeam.Capacity.Service)) == enabled?

assert {:ok, rows} =
         DB.query(DB, """
         SELECT name FROM sqlite_schema
         WHERE type = 'table' AND name IN ('capacity_schema_stamp', 'capacity_observations')
         ORDER BY name
         """)

expected_tables = if enabled?, do: [["capacity_observations"], ["capacity_schema_stamp"]], else: []
assert rows == expected_tables

device_id = "capacity-upgrade-check"

Devices.pair(DB, %{
  device_id: device_id,
  claimed_name: "Capacity Upgrade Check",
  platform: nil,
  model: nil
})

device = Devices.approve(DB, device_id)
Devices.set_user_admin(DB, device.user_id, true)

{_, listener, _, _} =
  Supervisor.which_children(Tightbeam.RuntimeSupervisor)
  |> Enum.find(fn {_, _, _, modules} -> modules == [Bandit] end)

{:ok, {_, port}} = ThousandIsland.listener_info(listener)
headers = [{~c"authorization", String.to_charlist("Bearer " <> device.token)}]

for {path, expected_status} <- [
      {"/api/sessions", 200},
      {"/api/capacity?refresh=cache", if(enabled?, do: 200, else: 503)}
    ] do
  assert {:ok, {{_, ^expected_status, _}, _, body}} =
           :httpc.request(
             :get,
             {~c"http://127.0.0.1:#{port}#{path}", headers},
             [timeout: 2_000],
             body_format: :binary
           )

  case path do
    "/api/sessions" ->
      assert %{"items" => sessions} = JSON.decode!(body)
      assert is_list(sessions)

    _ when enabled? ->
      assert %{"results" => results} = JSON.decode!(body)
      assert is_list(results)

    _ ->
      assert %{"error" => %{"code" => "CAPACITY_DISABLED"}} = JSON.decode!(body)
  end
end
