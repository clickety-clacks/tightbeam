defmodule Tightbeam.RailScopeTest do
  use ExUnit.Case, async: true

  alias Tightbeam.RailScope

  test "wildcard is valid only as the complete declaration" do
    refute RailScope.matches_agents?(["*", "engineering.coder"], ["engineering.coder"])
  end

  test "invalid inputs fail closed" do
    refute RailScope.matches_agents?(["*"], [nil])
    refute RailScope.matches_agents?("*", ["engineering.coder"])
  end
end
