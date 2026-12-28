# The opencode area against the real providers, with a test API key for each. Only
# `full` runs OpenAI; Anthropic requires `real:opencode-anthropic:restart` (docs/E2E.md).

defmodule Tightbeam.E2E.OpenCodeRealTest do
  use ExUnit.Case,
    async: true,
    parameterize:
      Tightbeam.E2E.leg_parameters("real", ["opencode-openai"]) ++
        Tightbeam.E2E.real_selection_parameters("opencode-anthropic:restart", [
          "opencode-anthropic"
        ])

  @moduletag area: "opencode"
  @moduletag real_selection: "real:opencode-anthropic:restart"

  import Tightbeam.E2E.OpenCode

  alias Tightbeam.E2E
  alias Tightbeam.E2E.Harnesses

  @moduletag timeout: 20 * 60_000

  test "a real agent runs a command and remembers it after a restart", context do
    leg = E2E.harness!(context.harness)
    gw = boot!(context, local: false)
    onboard_key!(gw, Harnesses.provider(leg.name), Harnesses.api_key(leg))

    session =
      spawn!(gw, ["--harness", "opencode", "--model", leg.model, "--effort", leg.effort])

    # Only its shell can know this.
    secret = Path.join(workdir(gw, session), "number.txt")
    File.mkdir_p!(Path.dirname(secret))
    number = "#{Enum.random(100_000..999_999)}"
    File.write!(secret, number)
    ask = "Run `cat number.txt` with your shell tool, then reply with the number it prints."
    assert Enum.any?(answer!(gw, session, ask), &(&1 =~ number)), inspect(answers(gw, session))

    File.rm!(secret)
    gw = restart!(gw)
    again = "Without using any tool, which number did that command print? Reply with it."
    assert Enum.any?(answer!(gw, session, again), &(&1 =~ number)), inspect(answers(gw, session))
  end
end
