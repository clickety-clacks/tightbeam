defmodule Tightbeam.LocalOpenAiRuntimeTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.Harness.Support
  alias Tightbeam.LocalOpenAi.Providers
  alias Tightbeam.PiProvider
  alias Tightbeam.PiProvider.LocalOpenAi

  @models_body ~s({"data":[{"id":"qwen3.5-35b","max_model_len":131072}]})

  describe "parse_model_ids/1" do
    test "accepts strict nonblank data[*].id only" do
      assert LocalOpenAi.parse_model_ids(@models_body) == ["qwen3.5-35b"]
    end

    test "rejects empty ids, alternate shapes, and whitespace ids" do
      assert LocalOpenAi.parse_model_ids(~s({"data":[{"id":""}]})) == []
      assert LocalOpenAi.parse_model_ids(~s({"models":[{"id":"spark"}]})) == []
      assert LocalOpenAi.parse_model_ids(~s({"data":[{"name":"spark"}]})) == []
      assert LocalOpenAi.parse_model_ids(~s({"data":[{"id":"   "}]})) == []
    end

    test "malformed JSON retains its decoder cause while returning an empty list" do
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert LocalOpenAi.parse_model_ids("!private-response") == []
        end)

      assert log =~ "Local OpenAI model catalog JSON decoding failed (invalid_byte)"
      refute log =~ "private-response"
    end
  end

  describe "Providers.validate_name/1" do
    test "accepts safe lowercase names" do
      assert Providers.validate_name("spark") == {:ok, "spark"}
      assert Providers.validate_name("spark-qwen") == {:ok, "spark-qwen"}
    end

    test "rejects blank, reserved, and invalid syntax" do
      assert {:error, _} = Providers.validate_name("")
      assert {:error, _} = Providers.validate_name("   ")
      assert {:error, reason} = Providers.validate_name("opencode-go")
      assert reason =~ "reserved"
      assert {:error, _} = Providers.validate_name("Spark")
      assert {:error, _} = Providers.validate_name("1spark")
    end
  end

  describe "malformed provider records" do
    @sentinel "sk-fixture-SENTINEL-0123456789abcdef"

    setup do
      base =
        Path.join(System.tmp_dir!(), "tb-local-openai-bad-#{System.unique_integer([:positive])}")

      File.mkdir_p!(Providers.providers_dir(base))

      File.write!(
        Providers.provider_path(base, "spark"),
        ~s({"name":"spark","apiKey":"#{@sentinel}" x})
      )

      on_exit(fn -> File.rm_rf(base) end)
      %{base: base}
    end

    test "a JSON parse failure is a named reason, not a crash, and omits the bytes", %{base: base} do
      assert {:error, reason} = Providers.read(base, "spark")
      assert reason =~ "is invalid: not valid JSON: invalid byte at offset"
      refute reason =~ @sentinel

      bytes = File.read!(Providers.provider_path(base, "spark"))
      assert Providers.hollow_reason(bytes) =~ "not valid JSON: invalid byte at offset"
    end

    test "materialization proceeds without them but logs why", %{base: base} do
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert PiProvider.named_local_providers(base) == []
        end)

      assert log =~ "Skipping unreadable local-openai provider \"spark\""
      assert log =~ "not valid JSON"
      refute log =~ @sentinel
    end

    test "a malformed named provider is logged and skipped beside a healthy provider", %{
      base: base
    } do
      {:ok, healthy} = Providers.encode_record("healthy", "https://healthy.example/v1")
      File.write!(Providers.provider_path(base, "healthy"), healthy)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:ok, [record]} = Providers.read_all(base)
          assert record.name == "healthy"
        end)

      assert log =~ "Skipping unreadable local-openai provider \"spark\""
      refute log =~ @sentinel
    end

    test "an unreadable named provider does not hide healthy providers", %{base: base} do
      File.rm!(Providers.provider_path(base, "spark"))
      File.mkdir!(Providers.provider_path(base, "broken"))
      {:ok, healthy} = Providers.encode_record("healthy", "https://healthy.example/v1")
      File.write!(Providers.provider_path(base, "healthy"), healthy)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:ok, [record]} = Providers.read_all(base)
          assert record.name == "healthy"
        end)

      assert log =~ "Skipping unreadable local-openai provider \"broken\""
      assert log =~ "eisdir"
    end
  end

  describe "Pi models.json materialization" do
    test "a keyless named provider uses Pi's non-secret local sentinel" do
      record = %{
        name: "spark",
        endpoint: "https://spark.example/v1",
        api_key: nil
      }

      {"spark", provider} = LocalOpenAi.pi_models_json_entry(record, @models_body)

      assert provider["apiKey"] == "local"
      assert provider["authHeader"] == false
    end

    test "an API-key provider materializes its banked key without the keyless marker" do
      record = %{
        name: "spark",
        endpoint: "https://spark.example/v1",
        api_key: "fixture-key"
      }

      {"spark", provider} = LocalOpenAi.pi_models_json_entry(record, @models_body)

      assert provider["apiKey"] == "fixture-key"
      refute Map.has_key?(provider, "authHeader")
    end
  end

  test "keyless liveness marks its curl response as a catalog trailer" do
    owner = self()

    transport = fn _target, request ->
      send(owner, {:request, request})
      {:ok, %{status: 200, headers: %{}, body: @models_body}}
    end

    target = %{
      host_config: %{ssh: nil},
      find_executable: fn
        "sh" -> "/bin/sh"
        "curl" -> "/usr/bin/curl"
      end
    }

    assert :live =
             LocalOpenAi.credential_live?(
               target,
               %{name: "spark", endpoint: "https://spark.example/v1", api_key: nil},
               transport: transport
             )

    assert_receive {:request, %{response: :catalog, command: ["/bin/sh", "-c", _script]}}
  end

  test "optional key is carried by a temporary 0600 header file, never process argv" do
    owner = self()
    secret = "TB_ARGV_NEGATIVE_SENTINEL"

    transport = fn _target, %{command: ["/bin/sh", "-c", script]} ->
      refute script =~ secret
      assert [_, path] = Regex.run(~r/-H "@([^"]+)"/, script)
      assert {:ok, %{mode: mode, size: size}} = File.stat(path)
      assert Bitwise.band(mode, 0o777) == 0o600
      assert size > 0
      # The token is unreadable to other users at every instant, including the create→chmod
      # window, because its containing directory is private (0700), not just the final file mode.
      assert {:ok, %{mode: dir_mode}} = File.stat(Path.dirname(path))
      assert Bitwise.band(dir_mode, 0o777) == 0o700
      send(owner, {:auth_path, path})
      {:ok, %{status: 200, headers: %{}, body: @models_body}}
    end

    target = %{
      host_config: %{ssh: nil},
      find_executable: fn
        "sh" -> "/bin/sh"
        "curl" -> "/usr/bin/curl"
      end
    }

    assert :live =
             LocalOpenAi.credential_live?(
               target,
               %{name: "keyed", endpoint: "https://keyed.example/v1", api_key: secret},
               transport: transport
             )

    assert_receive {:auth_path, path}
    refute File.exists?(path)
  end

  test "header cleanup failure is logged safely after a live local provider probe" do
    owner = self()
    secret = "TB_HEADER_CLEANUP_NEGATIVE_SENTINEL"

    transport = fn _target, %{command: ["/bin/sh", "-c", script]} ->
      assert [_, path] = Regex.run(~r/-H "@([^"]+)"/, script)
      File.chmod!(Path.dirname(path), 0o500)
      send(owner, {:sealed_header, path})
      {:ok, %{status: 200, headers: %{}, body: @models_body}}
    end

    target = %{
      host_config: %{ssh: nil},
      find_executable: fn
        "sh" -> "/bin/sh"
        "curl" -> "/usr/bin/curl"
      end
    }

    record = %{name: "keyed", endpoint: "https://keyed.example/v1", api_key: secret}

    {status, log} =
      ExUnit.CaptureLog.with_log(fn ->
        LocalOpenAi.credential_live?(target, record, transport: transport)
      end)

    assert_receive {:sealed_header, path}
    dir = Path.dirname(path)

    on_exit(fn ->
      File.chmod(dir, 0o700)
      File.rm_rf(dir)
    end)

    assert status == :live
    assert File.regular?(path)
    assert {:error, reason, _path} = File.rm_rf(dir)
    assert log =~ "Local OpenAI header cleanup failed (#{reason})"
    refute log =~ dir
    refute log =~ secret
  end

  test "missing local and remote catalog tools return bounded unknown results" do
    local = %{
      host_config: %{ssh: nil},
      find_executable: fn _ -> nil end
    }

    assert {:unknown, {:executable_not_found, "sh"}} =
             LocalOpenAi.credential_live?(
               local,
               %{name: "spark", endpoint: "https://spark.example/v1", api_key: nil},
               transport: fn _, _ -> flunk("transport must not run") end
             )

    remote = %{
      host_config: %{ssh: "fixture@remote"},
      find_executable: fn "ssh" -> "/usr/bin/ssh" end,
      sh: fn command ->
        if "/usr/bin/curl" in command, do: {"", 1}, else: {"", 0}
      end
    }

    assert {:unknown, {:executable_not_found, "/usr/bin/curl"}} =
             LocalOpenAi.credential_live?(
               remote,
               %{name: "spark", endpoint: "https://spark.example/v1", api_key: nil},
               transport: fn _, _ -> flunk("transport must not run") end
             )
  end

  test "selected remote host owns provider enumeration, keyed probe, and models materialization" do
    owner = self()
    remote_base = "/remote/tightbeam"
    secret = "TB_REMOTE_SECRET_MUST_NOT_APPEAR"

    state = %{
      base_dir: remote_base,
      credential_status: fn
        :opencode_go, _ -> {:needs_onboarding, :missing}
        :local_openai, _ -> :onboarded
      end,
      options: %{
        find_executable: fn "ssh" -> "/usr/bin/ssh" end,
        sh: fn command ->
          send(owner, {:remote_command, command})
          joined = Enum.join(command, " ")

          cond do
            String.contains?(joined, "/bin/ls -1") ->
              {"spark.json\n", 0}

            String.contains?(joined, "__TIGHTBEAM_API_KEY_PRESENT__") ->
              {~s({"name":"spark","type":"local-openai","endpoint":"https://spark.example/v1"}) <>
                 "\n__TIGHTBEAM_API_KEY_PRESENT__\n", 0}

            String.contains?(joined, "/bin/test") ->
              {"", 0}

            String.contains?(joined, "spark.example/v1/models") ->
              refute joined =~ secret
              assert joined =~ "/usr/bin/curl"
              {@models_body <> "\n200", 0}

            true ->
              flunk("unexpected remote command: #{inspect(command)}")
          end
        end
      },
      host_config: %{ssh: "fixture@remote", base_dir: remote_base}
    }

    assert {:ok, [entry]} = PiProvider.fetch_pi_catalog(state)
    assert entry.family == "spark/qwen3.5-35b"

    materialized = PiProvider.build_pi_models_json(state)
    assert get_in(JSON.decode!(materialized.bytes), ["providers", "spark", "models"]) != []

    assert materialized.remote_api_key_files == %{
             "spark" => "/remote/tightbeam/auth/pi-local/providers/spark.json"
           }

    commands = collect_remote_commands([])
    assert commands != []
    assert Enum.all?(commands, &(inspect(&1) =~ "/usr/bin/ssh"))
    refute Enum.any?(commands, &(inspect(&1) =~ secret))
  end

  test "remote Node probes retain failure causes while trying the next candidate" do
    secret = "private-probe-output"

    target = %{
      host_config: %{
        ssh: "fixture@remote",
        base_dir: "/fixture/remote-base",
        toolchain_dirs: ["/fixture/absent", "/fixture/closed"]
      },
      find_executable: fn "ssh" -> "/usr/bin/ssh" end,
      sh: fn command ->
        joined = Enum.join(command, " ")

        cond do
          joined =~ "/bin/ls -1" ->
            {"spark.json\n", 0}

          joined =~ "/fixture/absent/node" ->
            {"", 1}

          joined =~ "/fixture/closed/node" ->
            {:error, {:closed, secret}}

          joined =~ "/usr/bin/node" ->
            {secret, 255}

          joined =~ "/bin/test -x" and joined =~ "/opt/homebrew/bin/node" ->
            {"", 0}

          joined =~ "/opt/homebrew/bin/node" and joined =~ "JSON.parse" ->
            {~s({"name":"spark","type":"local-openai","endpoint":"https://spark.example/v1"}) <>
               "\n__TIGHTBEAM_API_KEY_ABSENT__\n", 0}
        end
      end
    }

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, [%{name: "spark"}]} = Providers.read_all_target(target)
      end)

    assert log =~ "Remote Node executable probe failed (transport closed: connection closed)"
    assert log =~ "Remote Node executable probe failed (exit status 255)"
    refute log =~ "probe failed (exit status 1)"
    refute log =~ secret
    refute log =~ "/fixture/"
    refute log =~ "fixture@remote"
  end

  test "remote provider read refuses when the redaction parser is unavailable" do
    secret = "TB_REMOTE_REDACTION_NO_PARSER_SECRET"

    state = %{
      base_dir: "/remote/tightbeam",
      options: %{
        find_executable: fn "ssh" -> "/usr/bin/ssh" end,
        sh: fn command ->
          joined = Enum.join(command, " ")

          cond do
            String.contains?(joined, "/bin/ls -1") ->
              {"spark.json\n", 0}

            String.contains?(joined, "pi.dev/api/models/providers/opencode-go") ->
              {~s({"luna":{"id":"luna","name":"Luna","provider":"opencode-go","contextWindow":1000,"maxTokens":100,"thinkingLevelMap":{"medium":"medium"}}}) <>
                 "\n200", 0}

            String.contains?(joined, "/bin/test") ->
              {"", 0}

            String.contains?(joined, "JSON.parse") ->
              {"", 65}

            true ->
              {~s({"name":"spark","type":"local-openai","endpoint":"https://spark.example/v1","apiKey":"#{secret}"}) <>
                 "\n__TIGHTBEAM_API_KEY_ABSENT__\n", 0}
          end
        end
      },
      host_config: %{ssh: "fixture@remote", base_dir: "/remote/tightbeam"}
    }

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, []} = Providers.read_all_target(state)
      end)

    assert log =~ "Skipping unreadable local-openai provider \"spark\""
    refute log =~ secret
  end

  test "remote provider read refuses malformed redaction output without returning its bytes" do
    owner = self()
    secret = "TB_REMOTE_REDACTION_MALFORMED_SECRET"
    descriptor = ~s({"name":"spark","apiKey":"#{secret}"})
    assert descriptor =~ secret

    state = %{
      base_dir: "/remote/tightbeam",
      options: %{
        find_executable: fn "ssh" -> "/usr/bin/ssh" end,
        sh: fn command ->
          joined = Enum.join(command, " ")

          cond do
            String.contains?(joined, "/bin/ls -1") ->
              {"spark.json\n", 0}

            String.contains?(joined, "pi.dev/api/models/providers/opencode-go") ->
              {~s({"luna":{"id":"luna","name":"Luna","provider":"opencode-go","contextWindow":1000,"maxTokens":100,"thinkingLevelMap":{"medium":"medium"}}}) <>
                 "\n200", 0}

            String.contains?(joined, "/bin/test") ->
              {"", 0}

            String.contains?(joined, "JSON.parse") ->
              output = "SyntaxError: malformed provider descriptor at position 18\n"

              send(owner, {:redactor_output, output, command})
              {output, 65}

            true ->
              {~s({"name":"spark","type":"local-openai","endpoint":"https://spark.example/v1","apiKey":"#{secret}"}) <>
                 "\n__TIGHTBEAM_API_KEY_PRESENT__\n", 0}
          end
        end
      },
      host_config: %{ssh: "fixture@remote", base_dir: "/remote/tightbeam"}
    }

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, []} = Providers.read_all_target(state)
      end)

    assert_receive {:redactor_output, output, command}
    refute output =~ secret
    refute inspect(command) =~ secret
    assert inspect(command) =~ "JSON.parse"
    assert log =~ "Skipping unreadable local-openai provider \"spark\""
    refute log =~ secret
  end

  test "a bad remote provider file does not remove healthy providers" do
    state = %{
      base_dir: "/remote/tightbeam",
      options: %{
        find_executable: fn "ssh" -> "/usr/bin/ssh" end,
        sh: fn command ->
          joined = Enum.join(command, " ")

          cond do
            String.contains?(joined, "/bin/ls -1") ->
              {"broken.json\nspark.json\n", 0}

            String.contains?(joined, "JSON.parse") and String.contains?(joined, "broken.json") ->
              {"SyntaxError: malformed provider descriptor\n", 65}

            String.contains?(joined, "JSON.parse") ->
              {~s({"name":"spark","type":"local-openai","endpoint":"https://spark.example/v1"}) <>
                 "\n__TIGHTBEAM_API_KEY_ABSENT__\n", 0}

            String.contains?(joined, "/bin/test") ->
              {"", 0}

            true ->
              flunk("unexpected remote command: #{inspect(command)}")
          end
        end
      },
      host_config: %{ssh: "fixture@remote", base_dir: "/remote/tightbeam"}
    }

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, [record]} = Providers.read_all_target(state)
        assert record.name == "spark"
      end)

    assert log =~ "Skipping unreadable local-openai provider \"broken\""
  end

  test "remote provider refusals that are not stdout keep their reason" do
    remote = fn redactor ->
      %{
        base_dir: "/remote/tightbeam",
        options: %{
          find_executable: fn "ssh" -> "/usr/bin/ssh" end,
          sh: fn command ->
            joined = Enum.join(command, " ")

            cond do
              String.contains?(joined, "/bin/ls -1") -> {"spark.json\n", 0}
              String.contains?(joined, "/bin/test") -> {"", 0}
              String.contains?(joined, "JSON.parse") -> redactor.()
              true -> {"", 0}
            end
          end
        },
        host_config: %{ssh: "fixture@remote", base_dir: "/remote/tightbeam"}
      }
    end

    # The redacted record decodes but fails its shape check: the refusal is
    # Tightbeam's own sentence and names the field.
    empty_endpoint = fn ->
      {~s({"name":"spark","type":"local-openai","endpoint":""}) <>
         "\n__TIGHTBEAM_API_KEY_ABSENT__\n", 0}
    end

    empty_log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, []} = Providers.read_all_target(remote.(empty_endpoint))
      end)

    assert empty_log =~ "Skipping unreadable local-openai provider \"spark\""
    assert empty_log =~ "endpoint is empty"

    # A transport exception keeps its message instead of becoming a bare atom.
    raised = fn -> raise "ssh transport broke for sk-fixture-SENTINEL-0123456789abcdef" end

    raised_log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, []} = Providers.read_all_target(remote.(raised))
      end)

    assert raised_log =~ "ssh transport broke for [REDACTED:token]"

    # An unexpected runner result keeps its classification and typed safe detail.
    unexpected = fn -> {~s({"apiKey":"TB_REMOTE_UNEXPECTED_RESULT_SECRET"}), :killed} end

    unexpected_log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, []} = Providers.read_all_target(remote.(unexpected))
      end)

    assert unexpected_log =~ "unexpected_result"
    assert unexpected_log =~ "killed"
    refute unexpected_log =~ "TB_REMOTE_UNEXPECTED_RESULT_SECRET"
  end

  test "unproven local models receive conservative capabilities" do
    body = ~s({"data":[{"id":"mystery-model","max_model_len":8192}]})
    record = %{name: "lab", endpoint: "https://lab.example/v1", api_key: nil}
    {"lab", provider} = LocalOpenAi.pi_models_json_entry(record, body)

    assert [%{"reasoning" => false}] = provider["models"]
    refute Map.has_key?(provider["compat"], "thinkingFormat")

    state = %{
      host_config: %{ssh: nil},
      find_executable: fn
        "sh" -> "/bin/sh"
        "curl" -> "/usr/bin/curl"
      end,
      options: %{sh: fn _command -> {body <> "\n200", 0} end}
    }

    assert {:ok, [entry]} = LocalOpenAi.fetch_catalog(state, record)
    assert entry.capabilities["tool_use"] == false
  end

  test "catalog credential transport decodes the trailing HTTP status" do
    target = %{
      host_config: %{ssh: nil},
      sh: fn ["/bin/sh", "-c", "probe"] -> {@models_body <> "\n200", 0} end
    }

    assert {:ok, %{status: 200, headers: %{}, body: @models_body}} =
             Support.credential_transport(target, %{
               command: ["/bin/sh", "-c", "probe"],
               response: :catalog
             })
  end

  test "catalog fetch logs a decoder cause without exposing the response or changing the refusal" do
    body = ~s({"private-response": [)
    record = %{name: "lab", endpoint: "https://lab.example/v1", api_key: nil}

    state = %{
      host_config: %{ssh: nil},
      find_executable: fn
        "sh" -> "/bin/sh"
        "curl" -> "/usr/bin/curl"
      end,
      options: %{sh: fn _command -> {body <> "\n200", 0} end}
    }

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert LocalOpenAi.fetch_catalog(state, record) == {:error, {:malformed_catalog, "lab"}}
      end)

    assert log =~ "Local OpenAI model catalog JSON decoding failed (unexpected_end)"
    refute log =~ "private-response"
  end

  describe "fetch_pi_catalog/1" do
    test "preserves the opencode-go provider key on a sole catalog failure" do
      base =
        Path.join(System.tmp_dir!(), "tb-pi-ocgo-failure-#{System.unique_integer([:positive])}")

      File.mkdir_p!(Providers.providers_dir(base))
      on_exit(fn -> File.rm_rf!(base) end)

      state = %{
        base_dir: base,
        credential_status: fn
          :opencode_go, _ -> :onboarded
          :local_openai, _ -> {:needs_onboarding, :missing}
        end,
        options: %{
          find_executable: fn
            "sh" -> "/bin/sh"
            "curl" -> "/usr/bin/curl"
          end,
          sh: fn _command -> {~s({"error":"fixture rejected"}) <> "\n401", 0} end
        },
        host_config: %{ssh: nil}
      }

      assert {:error,
              {:pi_catalog_provider_failed, :opencode_go,
               {:http_status, 401, ~s({"error":"fixture rejected"})}}} =
               PiProvider.fetch_pi_catalog(state)
    end

    test "OpenCode Go logs safe reasons for invalid catalog bodies with the existing refusal" do
      for {body, reason} <- [
            {"!private-catalog-data", :invalid_byte},
            {~s(["private-catalog-data"]), :non_object},
            {"{}", :empty_catalog}
          ] do
        state = %{
          host_config: %{ssh: nil},
          find_executable: fn
            "sh" -> "/bin/sh"
            "curl" -> "/usr/bin/curl"
          end,
          options: %{sh: fn _command -> {body <> "\n200", 0} end}
        }

        log =
          ExUnit.CaptureLog.capture_log(fn ->
            assert PiProvider.OpenCodeGo.fetch_catalog(state) == {:error, :malformed_catalog}
          end)

        assert log =~ "OpenCode Go model catalog is malformed (#{reason})"
        refute log =~ "private-catalog-data"
      end
    end

    test "preserves a named local provider key on a sole catalog failure" do
      base =
        Path.join(System.tmp_dir!(), "tb-pi-local-failure-#{System.unique_integer([:positive])}")

      File.mkdir_p!(Providers.providers_dir(base))

      File.write!(
        Providers.provider_path(base, "spark"),
        JSON.encode!(%{
          "name" => "spark",
          "type" => "local-openai",
          "endpoint" => "https://spark.example/v1"
        })
      )

      on_exit(fn -> File.rm_rf!(base) end)

      state = %{
        base_dir: base,
        credential_status: fn
          :opencode_go, _ -> {:needs_onboarding, :missing}
          :local_openai, _ -> :onboarded
        end,
        options: %{
          find_executable: fn
            "sh" -> "/bin/sh"
            "curl" -> "/usr/bin/curl"
          end,
          sh: fn _command -> {~s({"error":"fixture rejected"}) <> "\n401", 0} end
        },
        host_config: %{ssh: nil}
      }

      assert {:error,
              {:pi_catalog_provider_failed, "spark",
               {:local_openai_catalog_failed, "spark",
                {:http_status, 401, ~s({"error":"fixture rejected"})}}}} =
               PiProvider.fetch_pi_catalog(state)
    end

    test "aggregates opencode-go and named locals independently" do
      base =
        Path.join(
          System.tmp_dir!(),
          "tb-local-openai-runtime-#{System.unique_integer([:positive])}"
        )

      providers_dir = Providers.providers_dir(base)
      File.mkdir_p!(providers_dir)

      File.write!(
        Providers.provider_path(base, "spark"),
        JSON.encode!(%{
          "name" => "spark",
          "type" => "local-openai",
          "endpoint" => "https://spark.example/v1"
        })
      )

      on_exit(fn -> File.rm_rf!(base) end)

      state = %{
        base_dir: base,
        credential_status: fn
          :opencode_go, _ -> :onboarded
          :local_openai, _ -> :onboarded
        end,
        options: %{
          find_executable: fn
            "sh" -> "/bin/sh"
            "curl" -> "/usr/bin/curl"
          end,
          sh: fn command ->
            script = Enum.join(command, " ")

            cond do
              String.contains?(script, "pi.dev/api/models/providers/opencode-go") ->
                {~s({"luna":{"id":"luna","name":"Luna","provider":"opencode-go","contextWindow":1000,"maxTokens":100,"thinkingLevelMap":{"medium":"medium"}}}) <>
                   "\n200", 0}

              String.contains?(script, "spark.example/v1/models") ->
                {@models_body <> "\n200", 0}

              String.contains?(script, "dead.example/v1/models") ->
                {~s({"error":"down"}) <> "\n503", 0}

              true ->
                flunk("unexpected catalog probe: #{script}")
            end
          end
        },
        host_config: %{ssh: nil}
      }

      assert {:ok, entries} = PiProvider.fetch_pi_catalog(state)
      families = Enum.map(entries, & &1.family)
      assert "opencode-go/luna" in families
      assert "spark/qwen3.5-35b" in families

      spark = Enum.find(entries, &(&1.family == "spark/qwen3.5-35b"))
      assert spark.max_input_tokens == 131_072
      assert get_in(spark.capabilities, ["tool_use"]) == true
      assert get_in(spark.capabilities, ["developer_role"]) == false
      assert get_in(spark.capabilities, ["reasoning_effort"]) == false
    end

    test "one dead named provider does not poison another catalog" do
      base =
        Path.join(System.tmp_dir!(), "tb-local-openai-dead-#{System.unique_integer([:positive])}")

      providers_dir = Providers.providers_dir(base)
      File.mkdir_p!(providers_dir)

      for {name, endpoint} <- [
            {"spark", "https://spark.example/v1"},
            {"dead", "https://dead.example/v1"}
          ] do
        File.write!(
          Providers.provider_path(base, name),
          JSON.encode!(%{"name" => name, "type" => "local-openai", "endpoint" => endpoint})
        )
      end

      on_exit(fn -> File.rm_rf!(base) end)

      state = %{
        base_dir: base,
        credential_status: fn
          :opencode_go, _ -> {:needs_onboarding, :missing}
          :local_openai, _ -> :onboarded
        end,
        options: %{
          find_executable: fn
            "sh" -> "/bin/sh"
            "curl" -> "/usr/bin/curl"
          end,
          sh: fn command ->
            script = Enum.join(command, " ")

            cond do
              String.contains?(script, "spark.example/v1/models") ->
                {@models_body <> "\n200", 0}

              String.contains?(script, "dead.example/v1/models") ->
                {~s({"error":"down"}) <> "\n503", 0}

              true ->
                flunk("unexpected catalog probe: #{script}")
            end
          end
        },
        host_config: %{ssh: nil}
      }

      assert {:ok, entries} = PiProvider.fetch_pi_catalog(state)
      assert Enum.map(entries, & &1.family) == ["spark/qwen3.5-35b"]
    end
  end

  defp collect_remote_commands(acc) do
    receive do
      {:remote_command, command} -> collect_remote_commands([command | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
