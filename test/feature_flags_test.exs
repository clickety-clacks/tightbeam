defmodule Tightbeam.FeatureFlagsTest do
  use ExUnit.Case, async: true

  alias Tightbeam.FeatureFlags

  @doc_path Path.expand("../docs/feature-flags.md", __DIR__)

  test "the code and written registers contain the same active flags and switches" do
    documented =
      @doc_path
      |> File.read!()
      |> String.split(~r/^## /m)
      |> Enum.flat_map(fn section ->
        case String.split(section, "\n", parts: 2) do
          [heading, body]
          when heading in [
                 "Requested features behind a flag",
                 "Internal rollout and safety switches",
                 "Product settings"
               ] ->
            rows = Regex.scan(~r/^\| (.+?) \|/m, body, capture: :all_but_first)

            for [name] <- Enum.drop(rows, 2),
                name != "Automatic account switching on/off",
                do: String.trim(name)

          _ ->
            []
        end
      end)
      |> Enum.map(fn
        "`" <> _ = name -> String.trim(name, "`")
        name -> name
      end)
      |> Enum.sort()

    registered = FeatureFlags.register() |> Enum.map(& &1.name) |> Enum.sort()
    assert registered == documented
  end
end
