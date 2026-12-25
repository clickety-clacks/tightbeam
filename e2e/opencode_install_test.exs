# The opencode area: OpenCode beside the harnesses an installation already has.
# See e2e/opencode_test.exs.

defmodule Tightbeam.E2E.OpenCodeExistingInstallTest do
  # OpenCode turns itself on where it is on PATH. An installation that worked
  # before someone installed it must go on as it was.
  use Tightbeam.E2E.Case, area: "opencode", legs: :none

  import Tightbeam.E2E.OpenCode

  @moduletag timeout: 20 * 60_000
  @moduletag stands_in: "the language model, and Anthropic's API-key check"

  @harness_clis ~w(claude codex pi cursor-agent agy opencode)

  for {harness, first, second} <- [
        {"pi", "fake/e2e-echo", "fake/e2e-second"},
        {"claude", "claude-haiku-5-5", "claude-sonnet-5-5"}
      ] do
    @harness harness
    @models {first, second}

    test "installing opencode beside #{harness} changes nothing that ran before", context do
      without = path_with!([@harness])
      gw = boot!(context, path: without, providers: ["anthropic"], local: @harness == "pi")
      if @harness == "claude", do: onboard_key!(gw, "anthropic", "e2e-anthropic-key")

      {first, second} = @models
      old = spawn!(gw, ["--model", first])
      before = routes(gw, old, @models)
      assert %{spawned: @harness, tuned: {@harness, ^second}} = before
      cli!(gw, ["tune", "--session", old, "--model", first])

      with_opencode = install!() <> ":" <> without
      gw = restart!(%{gw | path: with_opencode}, [{"PATH", with_opencode}])
      model = if @harness == "pi", do: first, else: "anthropic/" <> first
      # It is on, and has models: what follows had it to choose.
      opencode = spawn!(gw, ["--harness", "opencode", "--model", model])
      assert ["OK"] = answer!(gw, opencode, "Say OK")

      assert routes(gw, old, @models) == before
    end
  end

  test "opencode is on wherever it is installed, and the default where it is alone", context do
    gw = boot!(context, path: install!() <> ":" <> path_with!([]))
    session = spawn!(gw, ["--model", "fake/e2e-echo"])
    assert harness(gw, session) == "opencode"
    assert ["OK"] = answer!(gw, session, "Say OK")
  end

  # Where a spawn and a tune that name only a model go, and one that names nothing.
  defp routes(gw, session, {first, second}) do
    spawned = spawn!(gw, ["--model", first])
    assert ["OK"] = answer!(gw, spawned, "Say OK")
    cli!(gw, ["tune", "--session", session, "--model", second])
    assert ["OK"] = answer!(gw, session, "Say OK")
    [%{"model" => model}] = query(gw, "SELECT model FROM sessions WHERE sessionKey='#{session}'")

    default =
      case cli(gw, ["spawn", "--display", "Default #{unique()}"]) do
        {out, 0} -> harness(gw, json!(out)["sessionKey"])
        {out, _refused} -> out
      end

    %{spawned: harness(gw, spawned), tuned: {harness(gw, session), model}, default: default}
  end

  defp unique, do: System.unique_integer([:positive])

  defp harness(gw, session) do
    [%{"harness" => harness}] =
      query(gw, "SELECT harness FROM sessions WHERE sessionKey='#{session}'")

    harness
  end

  # This run's PATH, with only these harnesses' CLIs on it.
  defp path_with!(harnesses) do
    dir = Path.join([Tightbeam.E2E.config().run_root, "tests", "path-#{unique()}"])
    File.mkdir_p!(dir)
    pi = if "pi" in harnesses, do: [Tightbeam.E2E.PiCli.install!()], else: []

    kept =
      for folder <- pi ++ String.split(System.get_env("PATH"), ":", trim: true),
          File.dir?(folder) do
        clis = Enum.filter(@harness_clis, &File.exists?(Path.join(folder, &1)))

        if clis -- harnesses == [] do
          folder
        else
          # Its other programs, through links.
          links = Path.join(dir, "#{unique()}")
          File.mkdir_p!(links)

          for name <- File.ls!(folder),
              name not in (@harness_clis -- harnesses),
              do: File.ln_s!(Path.join(folder, name), Path.join(links, name))

          links
        end
      end

    Enum.join(kept, ":")
  end
end
