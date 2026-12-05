defmodule Tightbeam.WakeTriggers do
  @moduledoc false

  @columns ~w(dueAt conditionKind conditionScope conditionAfterId waitMode predicate
    resolverKind resolverId resolverHolder resolverAddressee originatingTurnSeq recognitionAt
    recognitionPath recognitionReason recognitionEvidence recognitionDisposition recognitionTransition)

  @fields Enum.map(@columns, &(&1 |> Macro.underscore() |> String.to_atom()))
  @cleared Map.new(@fields, &{&1, nil})
  @json_fields [:predicate, :recognition_evidence, :recognition_transition]

  def columns, do: @columns

  def split_for_write(wake, no_deadline) do
    inline = Map.merge(wake, %{@cleared | due_at: no_deadline})

    values =
      Enum.map(@fields, fn field ->
        value = Map.fetch!(wake, field)
        if field in @json_fields and value != nil, do: JSON.encode!(value), else: value
      end)

    {inline, [wake.wake_id | values]}
  end

  def field_sql(wake, nil, column), do: "#{wake}.#{column}"

  def field_sql(wake, trigger, column) do
    "(CASE WHEN #{trigger}.wakeId IS NULL THEN #{wake}.#{column} ELSE #{trigger}.#{column} END)"
  end
end
