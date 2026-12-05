defmodule Tightbeam.WakeTriggers do
  @moduledoc false

  @columns ~w(dueAt conditionKind conditionScope conditionAfterId waitMode predicate
    resolverKind resolverId resolverHolder resolverAddressee originatingTurnSeq recognitionAt
    recognitionPath recognitionReason recognitionEvidence recognitionDisposition recognitionTransition)

  def columns, do: @columns

  def field_sql(wake, nil, column), do: "#{wake}.#{column}"

  def field_sql(wake, trigger, column) do
    "(CASE WHEN #{trigger}.wakeId IS NULL THEN #{wake}.#{column} ELSE #{trigger}.#{column} END)"
  end
end
