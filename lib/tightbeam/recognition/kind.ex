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
  recorded during the commit into facts. `replay/3` runs in its own
  transaction, which also settles the row, so its effects happen exactly once.
  A handler keeps a `replay/3` clause for every facts version it still reads.
  """

  @type outcome :: :ok | {:await_fact, String.t(), String.t()} | {:defer_until, integer()}

  @doc "The stored operation kind."
  @callback kind() :: String.t()

  @doc "The facts version this build writes."
  @callback version() :: pos_integer()

  @doc "Facts owed for a committed result, or `:none` when nothing is owed."
  @callback describe(result :: term(), transitions :: [map()]) ::
              {:owe, source :: String.t(), facts :: map()} | :none

  @doc "Carry out the work for one stored row inside the settling transaction."
  @callback replay(Tightbeam.DB.Txn.t(), kind_version :: pos_integer(), facts :: map()) ::
              outcome()
end
