defmodule Tightbeam.HarklightAgentTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.HarklightAgent

  for {name, function, input, argv} <- [
        {"pending read prepare", :read_args, ["handle", :prepare],
         ~w(read --session handle --pending --prepare)},
        {"pending read resume", :read_args, ["handle", {:resume, "token"}],
         ~w(read --session handle --pending --resume token)},
        {"progress with note", :progress_args, ["handle", "item", 35, "Working", "A note"],
         ~w(progress --session handle --request item --percent 35 --stage Working --note) ++
           ["A note"]}
      ] do
    @function function
    @input input
    @argv argv

    test "#{name} retains its argument order" do
      assert apply(HarklightAgent, @function, @input) == @argv
    end
  end

  @tag :tmp_dir
  test "lookup uses PATH in order and runners preserve the command environment", %{tmp_dir: tmp} do
    first = Path.join(tmp, "first")
    second = Path.join(tmp, "second")
    File.mkdir_p!(first)
    File.mkdir_p!(second)
    first_executable = Path.join(first, "harklight-agent")
    second_executable = Path.join(second, "harklight-agent")
    previous_path = System.fetch_env!("PATH")
    env_key = "HARKLIGHT_AGENT_WRAPPER_TEST_VALUE"
    previous_value = System.get_env(env_key)

    on_exit(fn ->
      System.put_env("PATH", previous_path)

      if previous_value,
        do: System.put_env(env_key, previous_value),
        else: System.delete_env(env_key)
    end)

    System.put_env("PATH", first <> ":" <> second)
    System.put_env(env_key, "inherited value")

    assert HarklightAgent.find_executable() == nil
    assert HarklightAgent.runner([], "harklight_cli_missing") == {:error, "harklight_cli_missing"}
    assert HarklightAgent.runner([], :pending) == {:error, :pending}
    injected = fn args -> {inspect(args), 9} end
    assert HarklightAgent.runner([runner: injected], :pending) == {:ok, injected}

    for executable <- [first_executable, second_executable] do
      File.write!(executable, """
      #!/bin/sh
      printf '%s\n' "$0" "$PWD" "$HARKLIGHT_AGENT_WRAPPER_TEST_VALUE" "$@"
      printf '%s\n' 'from stderr' >&2
      exit 7
      """)
    end

    File.chmod!(second_executable, 0o755)
    assert HarklightAgent.find_executable() == second_executable
    assert {:ok, runner} = HarklightAgent.runner([], :pending)
    File.chmod!(first_executable, 0o755)
    assert HarklightAgent.find_executable() == first_executable

    assert runner.(HarklightAgent.result_args("item with spaces", "applied")) ==
             {Enum.join(
                [
                  second_executable,
                  File.cwd!(),
                  "inherited value",
                  "result",
                  "--item-id",
                  "item with spaces",
                  "--status",
                  "applied",
                  "from stderr",
                  ""
                ],
                "\n"
              ), 7}
  end

  @tag :tmp_dir
  test "a named account runs the Agent with its settings over the inherited environment",
       %{tmp_dir: tmp} do
    executable = Path.join(tmp, "harklight-agent")
    previous_path = System.fetch_env!("PATH")
    previous_accounts = Application.fetch_env(:tightbeam, :harklight_accounts)

    previous_values =
      for key <- ~w(HARKLIGHT_IDENTITY_DIR HARKLIGHT_CA_FILE HARKLIGHT_API_VERSION),
        do: {key, System.get_env(key)}

    on_exit(fn ->
      System.put_env("PATH", previous_path)

      for {key, value} <- previous_values,
          do: if(value, do: System.put_env(key, value), else: System.delete_env(key))

      case previous_accounts do
        {:ok, value} -> Application.put_env(:tightbeam, :harklight_accounts, value)
        :error -> Application.delete_env(:tightbeam, :harklight_accounts)
      end
    end)

    File.write!(executable, """
    #!/bin/sh
    printf '%s|%s|%s|%s\n' "${HARKLIGHT_IDENTITY_DIR-unset}" "${HARKLIGHT_CA_FILE-unset}" "${HARKLIGHT_API_VERSION-unset}" "$*"
    """)

    File.chmod!(executable, 0o755)
    System.put_env("PATH", tmp <> ":" <> previous_path)
    System.put_env("HARKLIGHT_IDENTITY_DIR", "/local-identity")
    System.put_env("HARKLIGHT_CA_FILE", "/local-ca.pem")
    # Tightbeam's own API version wins over an inherited or configured one.
    System.put_env("HARKLIGHT_API_VERSION", "2099-01-01")

    Application.put_env(:tightbeam, :harklight_accounts, %{
      "hosted" => %{
        "HARKLIGHT_IDENTITY_DIR" => "/hosted-identity",
        "HARKLIGHT_CA_FILE" => nil,
        "HARKLIGHT_API_VERSION" => "2099-01-01"
      }
    })

    assert {:ok, default} = HarklightAgent.runner([], :pending)
    version = Tightbeam.HarklightAccounts.api_version()
    assert version == "2026-12-09"

    assert default.(["journal-id"]) ==
             {"/local-identity|/local-ca.pem|#{version}|journal-id\n", 0}

    assert {:ok, hosted} = HarklightAgent.runner([harklight_account: "hosted"], :pending)
    assert hosted.(["journal-id"]) == {"/hosted-identity|unset|#{version}|journal-id\n", 0}

    assert HarklightAgent.runner([harklight_account: "missing"], :pending) ==
             {:error, "harklight_account_unknown"}

    injected = fn args, account -> {inspect({args, account}), 0} end

    assert {:ok, named} =
             HarklightAgent.runner([runner: injected, harklight_account: "hosted"], :pending)

    assert named.(["journal-id"]) == {inspect({["journal-id"], "hosted"}), 0}
  end
end
