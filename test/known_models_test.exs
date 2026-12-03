defmodule Tightbeam.KnownModelsTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{KnownModels, Model}

  @moduletag :tmp_dir

  setup %{tmp_dir: base} do
    for key <- [:known_models, :known_models_refresh] do
      previous = Application.fetch_env(:tightbeam, key)
      Application.delete_env(:tightbeam, key)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:tightbeam, key, value)
          :error -> Application.delete_env(:tightbeam, key)
        end
      end)
    end

    on_exit(fn ->
      :persistent_term.erase({KnownModels.Lookup, :refreshed})
      :persistent_term.erase({KnownModels.Lookup, :shipped})
    end)

    %{base: base}
  end

  test "the asset is packaged and lookups need the catalog opt-in", ctx do
    path = Application.app_dir(:tightbeam, "priv/known-models-v1.json")
    assert {:ok, _} = path |> File.read!() |> KnownModels.decode()

    Application.put_env(:tightbeam, :known_models_refresh, true)
    refute KnownModels.refresh_enabled?()

    assert {KnownModels, base_dir: ctx.base} in Tightbeam.Application.children(%{
             base_dir: ctx.base
           })

    assert KnownModels.lookup("codex", "gpt-5.6-sol") == nil

    Application.put_env(:tightbeam, :known_models, true)
    assert KnownModels.refresh_enabled?()
    Application.delete_env(:tightbeam, :known_models_refresh)
    start_supervised!({KnownModels, base_dir: ctx.base})

    assert %{"max_input_tokens" => 272_000} = KnownModels.lookup("codex", "gpt-5.6-sol")
    assert KnownModels.lookup("claude", "gpt-5.6-sol") == nil
    assert KnownModels.lookup("codex", "arbitrary-provider-model") == nil

    assert %{"max_input_tokens" => nil, "efforts" => nil} =
             KnownModels.lookup("claude", Model.new("claude-fable-5", context: "1m"))

    assert KnownModels.lookup("claude", "claude-fable-5") == nil
  end

  test "only retired Claude subscriptions use bundled rows with the flag unset or false", ctx do
    start_supervised!({KnownModels, base_dir: ctx.base})
    retired = {:unavailable, :subscription_catalog_unavailable}
    model = Model.new("claude-haiku-5-5")

    for flag <- [:unset, false] do
      if flag == :unset,
        do: Application.delete_env(:tightbeam, :known_models),
        else: Application.put_env(:tightbeam, :known_models, flag)

      Application.put_env(:tightbeam, :known_models_refresh, true)
      refute KnownModels.refresh_enabled?()
      assert %{"max_input_tokens" => 1_000_000} = KnownModels.lookup("claude", model, retired)
      assert nil == KnownModels.lookup("claude", model, {:unavailable, :empty_inventory})
      assert nil == KnownModels.lookup("claude", model, :fresh)
      assert nil == KnownModels.lookup("codex", Model.new("gpt-5.6-sol"), retired)

      assert %{"max_input_tokens" => nil, "efforts" => nil} =
               KnownModels.lookup("claude", Model.new("claude-fable-5", context: "1m"), retired)
    end
  end

  test "refresh needs both opt-ins and falls back while leaving the last good file intact", ctx do
    path = Path.join(ctx.base, "known-models-v1.cache.json")
    Application.put_env(:tightbeam, :known_models, true)
    parent = self()

    fetch = fn ->
      send(parent, {:fetch, self()})

      receive do
        :fail_load_cacerts -> :erlang.error({:failed_load_cacerts, :enoent})
        {:fetch_result, response} -> response
      end
    end

    assert {KnownModels, base_dir: ctx.base} in Tightbeam.Application.children(%{
             base_dir: ctx.base
           })
    worker = start_supervised!({KnownModels, base_dir: ctx.base, fetch: fetch})
    _ = :sys.get_state(worker)
    refute_received {:fetch, _}
    refute File.exists?(path)

    Application.put_env(:tightbeam, :known_models_refresh, true)
    assert {KnownModels, base_dir: ctx.base} in Tightbeam.Application.children(%{
             base_dir: ctx.base
           })
    send(worker, :refresh)
    assert_receive {:fetch, ^worker}

    # A lookup can complete even while the refresh worker is waiting on I/O.
    assert %{"max_input_tokens" => 272_000} = KnownModels.lookup("codex", "gpt-5.6-sol")
    refreshed = catalog(123)
    send(worker, {:fetch_result, {:ok, refreshed}})
    _ = :sys.get_state(worker)
    assert File.read!(path) == refreshed
    assert %{"max_input_tokens" => 123} = KnownModels.lookup("codex", "gpt-5.6-sol")
    assert %{"max_input_tokens" => 200_000} =
             KnownModels.lookup("claude", "claude-haiku-4-5-20251001")

    send(worker, :refresh)
    assert_receive {:fetch, ^worker}
    assert %{"max_input_tokens" => 123} = KnownModels.lookup("codex", "gpt-5.6-sol")
    replacement = catalog(456)
    send(worker, {:fetch_result, {:ok, replacement}})
    _ = :sys.get_state(worker)
    assert File.read!(path) == replacement
    assert %{"max_input_tokens" => 456} = KnownModels.lookup("codex", "gpt-5.6-sol")

    for rejected <- [{:ok, catalog(-1)}, {:error, :unreachable}] do
      send(worker, :refresh)
      assert_receive {:fetch, ^worker}
      send(worker, {:fetch_result, rejected})
      _ = :sys.get_state(worker)

      assert %{"max_input_tokens" => 272_000} = KnownModels.lookup("codex", "gpt-5.6-sol")
      assert File.read!(path) == replacement
      assert File.ls!(ctx.base) == ["known-models-v1.cache.json"]
    end

    send(worker, :refresh)
    assert_receive {:fetch, ^worker}
    send(worker, :fail_load_cacerts)
    _ = :sys.get_state(worker)

    assert Process.whereis(KnownModels) == worker
    assert %{"max_input_tokens" => 272_000} = KnownModels.lookup("codex", "gpt-5.6-sol")
    assert File.read!(path) == replacement

    send(worker, :refresh)
    assert_receive {:fetch, ^worker}
    recovered = catalog(789)
    send(worker, {:fetch_result, {:ok, recovered}})
    _ = :sys.get_state(worker)

    assert File.read!(path) == recovered
    assert %{"max_input_tokens" => 789} = KnownModels.lookup("codex", "gpt-5.6-sol")
  end

  defp catalog(limit) do
    JSON.encode!(%{
      version: 1,
      harnesses: %{"codex" => %{"gpt-5.6-sol" => %{max_input_tokens: limit, efforts: nil}}}
    })
  end
end
