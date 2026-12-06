defmodule Tightbeam.FollowUpReplay do
  @moduledoc false
  # Helpers for tests that stop a commit's follow-up after the commit and
  # replay it under a later build.

  import ExUnit.Assertions
  import ExUnit.CaptureIO

  defmodule EffectRefusal do
    @moduledoc false
    # Forwards every database call, except that it refuses the first effect
    # transaction. The commit lands and its follow-up is left owed, as when
    # the caller stops right after the commit.
    use GenServer
    def start_link(db), do: GenServer.start_link(__MODULE__, db)
    def init(db), do: {:ok, %{db: db, refused: false}}

    def handle_call({:transaction_until, _, _}, _from, %{refused: false} = state),
      do: {:reply, {:error, %Tightbeam.DB.Overloaded{}}, %{state | refused: true}}

    def handle_call(request, _from, state),
      do: {:reply, GenServer.call(state.db, request, :infinity), state}
  end

  @doc """
  Recompile `module` from its source file with one extra function, as a later
  build would, so its checksum changes. The loaded build is restored when the
  test exits.
  """
  def later_build!(module, source_path) do
    {^module, beam, file} = :code.get_object_code(module)
    before = module.module_info(:md5)

    ExUnit.Callbacks.on_exit(fn ->
      :code.purge(module)
      {:module, ^module} = :code.load_binary(module, file, beam)
    end)

    source = File.read!(source_path)
    later = String.replace(source, ~r/\nend\s*\z/, "\n\n  def later_build?, do: true\nend\n")
    assert later != source
    capture_io(:stderr, fn -> Code.compile_string(later, Path.basename(source_path)) end)
    assert module.module_info(:md5) != before
    :ok
  end

  @doc "The source path of a project module, for `later_build!/2`."
  def source_path(relative), do: Path.expand(Path.join("../..", relative), __DIR__)

  @doc "Make every unflagged follow-up due and run one retry pass."
  def retry_now(db) do
    retry = :sys.get_state(GenServer.whereis(db)).retry
    :ok = Tightbeam.DB.execute(db, "UPDATE pending_recognition SET nextAt=0 WHERE flagged=0")
    send(retry, :retry)
    :sys.get_state(retry, 30_000)
    :ok
  end

  @doc "Turn follow-up data rows on or off for one test, restoring the setting after it."
  def data_rows!(setting) when is_boolean(setting) do
    previous = Application.fetch_env(:tightbeam, :follow_up_data_rows)

    ExUnit.Callbacks.on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:tightbeam, :follow_up_data_rows, value)
        :error -> Application.delete_env(:tightbeam, :follow_up_data_rows)
      end
    end)

    Application.put_env(:tightbeam, :follow_up_data_rows, setting)
  end

  @doc "The pending follow-up rows as `[version, payload, attempts, flagged]`, data rows first."
  def pending(db) do
    {:ok, rows} =
      Tightbeam.DB.query(
        db,
        "SELECT version,payload,attempts,flagged FROM pending_recognition ORDER BY version DESC,rowid"
      )

    rows
  end
end
