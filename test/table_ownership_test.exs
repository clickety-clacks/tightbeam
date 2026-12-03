Code.require_file("support/table_ownership/check.exs", __DIR__)

defmodule Tightbeam.TableOwnershipTest do
  use ExUnit.Case, async: true

  alias Tightbeam.TableOwnershipCheck, as: Check

  test "only the table owner and recorded historical migrations write sessions" do
    path = Check.migration_writers_path()
    baseline = path |> File.read!() |> Check.read_writers()
    %{new: new, stale: stale} = Check.difference(Check.outside_writers(), baseline)

    assert Enum.empty?(new), """
    New writers outside the sessions owner:
    #{format_paths(new)}
    Use Tightbeam.SessionStore for live session writes.
    """

    assert Enum.empty?(stale), """
    Migration files no longer writing sessions:
    #{format_paths(stale)}
    Remove those entries from #{path}.
    """

    base_ref = System.get_env("DEPENDENCY_DIRECTION_PR_BASE", "")

    if base_ref != "" do
      {ancestor, 0} = System.cmd("git", ["merge-base", "HEAD", base_ref])
      object = "#{String.trim(ancestor)}:#{path}"

      case System.cmd("git", ["cat-file", "-e", object], stderr_to_stdout: true) do
        {_, 0} ->
          {previous, 0} = System.cmd("git", ["show", object])
          additions = MapSet.difference(baseline, Check.read_writers(previous))

          assert Enum.empty?(additions), """
          The sessions migration writer list may only shrink:
          #{format_paths(additions)}
          """

        {_output, 128} ->
          :ok
      end
    end
  end

  test "a new outside write and a stale migration entry both fail the comparison" do
    writer = ~S'''
    defmodule Tightbeam.Example do
      def change(txn), do: Txn.q(txn, "UPDATE " <> ~s(main."sessions" SET state='retired'))
    end
    '''

    reader = ~S'''
    defmodule Tightbeam.Example do
      def read(db), do: DB.query(db, "SELECT state FROM sessions")
    end
    '''

    assert Check.outside_writer?(writer)
    refute Check.outside_writer?(reader)

    actual = MapSet.new(["lib/new_writer.ex"])
    baseline = MapSet.new(["lib/removed_migration.ex"])

    assert Check.difference(actual, baseline) == %{
             new: MapSet.new(["lib/new_writer.ex"]),
             stale: MapSet.new(["lib/removed_migration.ex"])
           }
  end

  test "only the declared module is allowed to own the writes in a file" do
    owner = ~S'''
    defmodule Tightbeam.SessionStore do
      def change(txn), do: Txn.q(txn, "DELETE FROM [sessions]")
    end
    '''

    outside = ~S'''
    defmodule Tightbeam.Example do
      def change(txn), do: Txn.q(txn, "DELETE FROM [sessions]")
    end
    '''

    refute Check.outside_writer?(owner)
    assert Check.outside_writer?(owner <> outside)
  end

  @tag :tmp_dir
  test "a task under lib/mix/tasks is included in the source check", %{tmp_dir: root} do
    lib = Path.join(root, "lib")
    task = Path.join(lib, "mix/tasks/example.ex")
    File.mkdir_p!(Path.dirname(task))

    File.write!(task, ~S"""
    defmodule Mix.Tasks.Example do
      def run(db), do: DB.query(db, "DELETE FROM sessions")
    end
    """)

    assert Check.outside_writers(lib) == MapSet.new([task])
  end

  test "a nested module cannot write through its parent's ownership exemption" do
    assert Check.outside_writer?(~S"""
           defmodule Tightbeam.SessionStore do
             defmodule Helper do
               def change(txn), do: Txn.q(txn, "DELETE FROM sessions")
             end
           end
           """)
  end

  test "documentation and quoted SQL read values are not writes" do
    refute Check.outside_writer?(~S"""
           defmodule Tightbeam.Example do
             @moduledoc "Update sessions through SessionStore."
             @doc "DELETE FROM sessions belongs to the owner."
             def read(db), do: DB.query(db, "SELECT 'delete from sessions', 'quoted ''update sessions'' value'")
           end
           """)
  end

  defp format_paths(paths), do: paths |> Enum.sort() |> Enum.map_join("\n", &"  #{&1}")
end
