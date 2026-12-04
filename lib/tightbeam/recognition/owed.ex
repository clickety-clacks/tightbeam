defmodule Tightbeam.Recognition.Owed do
  @moduledoc false
  # What a converted site's commit owes, carried from the prepare step to the
  # kind's describe/2: the value the caller receives, the condition facts the
  # follow-up recognizes and, when the follow-up's transitions could not be
  # built in the commit, the sanitised cause. Never stored as such.
  defstruct [:value, fact_ids: [], unbuildable: nil]
end
