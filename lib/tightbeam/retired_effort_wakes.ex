defmodule Tightbeam.RetiredEffortWakes do
  @moduledoc false

  @doc false
  def retired_prompt_sql(mode, wake \\ "wakes") when mode in [:match, :exclude] do
    predicate = """
    (COALESCE(#{wake}.obligationRef,'') LIKE 'effort-holder-prod:%'
      OR COALESCE(#{Tightbeam.WakeMessages.prompt_sql(wake)},'') LIKE 'Effort check-in % expired after 24 hours%')
    """

    case mode do
      :match -> predicate
      :exclude -> "NOT " <> predicate
    end
  end
end
