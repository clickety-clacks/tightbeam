defmodule Tightbeam.Schema.RouteIdentifiersScopeTest do
  use ExUnit.Case, async: true

  alias Tightbeam.Schema.RouteIdentifiers

  # The upgrade runs inside one writer transaction at boot. A database-wide
  # foreign_key_check would read every child table of a large live database;
  # the rebuild keeps rowids and values, so only the rebuilt tables are checked.
  test "the route identifier rebuild checks foreign keys only on the rebuilt tables" do
    assert RouteIdentifiers.checked_tables() == ~w(sessions subagent_markers)

    source = File.read!(Path.join(File.cwd!(), "lib/tightbeam/schema/route_identifiers.ex"))
    refute source =~ ~r/foreign_key_check(?!\()/
    refute source =~ "PRAGMA foreign_key_check"
  end
end
