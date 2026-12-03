defmodule Tightbeam.Recognition.Kind do
  @moduledoc """
  One kind of follow-up work owed after a commit, stored as data.

  A version-2 `pending_recognition` row names a kind, the version of that kind's
  facts, a stable source id and the facts themselves. It never names a module
  or a function, so the installed build decides how to carry the work out and a
  handler may change between the build that wrote the row and the build that
  replays it.

  `describe/2` runs inside the committing transaction and must not read or
  write stored state: it only turns the prepared result and the transitions
  recorded during the commit into facts.

  A handler carries the work out in one of two ways, chosen by the handler and
  never recorded in the row:

    * `replay/3` runs in its own transaction, which also settles the row, so
      its effects happen exactly once.
    * `run/4` runs outside any transaction, for work that commits its own
      effects in several steps (filing remedies do). The row settles in a later
      transaction, so the work is at least once: a crash between its effects
      and the settlement runs it again, and the handler must tolerate that.

  A handler keeps a clause for every facts version it still reads.
  """

  @type outcome ::
          :ok
          | {:await_fact, String.t(), String.t()}
          | {:defer_until, integer()}
          | {:deliver, [term()]}

  @doc "The stored operation kind."
  @callback kind() :: String.t()

  @doc "The facts version this build writes."
  @callback version() :: pos_integer()

  @doc """
  Facts owed for a committed result, or `:none` when nothing is owed. The
  facts are written at the kind's `version/0` unless a version is given.
  """
  @callback describe(result :: term(), transitions :: [map()]) ::
              {:owe, source :: String.t(), facts :: map()}
              | {:owe, source :: String.t(), facts :: map(), kind_version :: pos_integer()}
              | :none

  @doc "Carry out the work for one stored row inside the settling transaction."
  @callback replay(Tightbeam.DB.Txn.t(), kind_version :: pos_integer(), facts :: map()) ::
              outcome()

  @doc "Carry out the work for one stored row outside any transaction."
  @callback run(
              Tightbeam.DB.server(),
              id :: String.t(),
              kind_version :: pos_integer(),
              facts :: map()
            ) :: outcome()

  @doc """
  Make the deliveries a `replay/3` returned as `{:deliver, deliveries}`. Runs
  after the replay commits and outside any transaction; the row settles only
  afterwards, so delivery is at least once. Required for a kind that returns
  `{:deliver, _}`.
  """
  @callback deliver(Tightbeam.DB.server(), deliveries :: [term()]) :: term()

  @optional_callbacks replay: 3, run: 4, deliver: 2
end
