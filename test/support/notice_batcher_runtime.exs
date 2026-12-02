[payload, base, scenario] = System.argv()
true = Path.expand(payload) == Path.expand(Application.app_dir(:tightbeam))
false = File.exists?(base)
{:ok, _} = Application.ensure_all_started(:exqlite)
{:ok, _} = Application.ensure_all_started(:crypto)
Application.put_env(:ex_unit, :assert_receive_timeout, 1_000)
Application.put_env(:tightbeam, :autostart, false)
Application.put_env(:tightbeam, :fixture_harness, true)
Application.put_env(:tightbeam, :local_host_name, "testhost")
Application.put_env(:tightbeam, :base_dir, base)

# Hang bound for the whole case: the parent waits on this VM without a bound.
spawn(fn ->
  receive do
  after
    Tightbeam.NoticeBatcherFixture.case_deadline_ms() ->
      IO.puts("notice-batcher-case: #{scenario}: exceeded case deadline")
      System.halt(124)
  end
end)

Tightbeam.NoticeBatcherFixture.run_case!(String.to_integer(scenario), base)
