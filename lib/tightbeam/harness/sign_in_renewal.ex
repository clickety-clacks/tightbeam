defmodule Tightbeam.Harness.SignInRenewal do
  @moduledoc """
  Renews harness sign-ins before they expire, through the harness adapters.

  A harness renews its own sign-in only while it runs, so on a host where it
  sits idle long enough its access token ages out and the next check reads the
  sign-in as rejected. Every adapter says when its sign-in is next due
  (`c:Tightbeam.Harness.sign_in_renewal_due/1`) and renews it with its
  vendor's own mechanism (`c:Tightbeam.Harness.renew_sign_in/1`), or says
  plainly that it has nothing to renew. Core decides only when to ask and
  records what the adapter answered; it holds no vendor knowledge.

  Behind the `TIGHTBEAM_SIGN_IN_RENEWAL` flag.
  """

  @type outcome ::
          {:no_renewal, String.t()}
          | {:not_due, non_neg_integer()}
          | :renewed
          | {:not_renewed, term()}

  @doc "Whether the proactive renewal flag is on."
  @spec enabled?() :: boolean()
  def enabled?, do: Tightbeam.FeatureFlags.read(:sign_in_renewal) == true

  @doc """
  Ask `module` to renew its sign-in on the host `context` names when the
  adapter says it is due. `now` is wall-clock milliseconds.
  """
  @spec renew_if_due(module(), map(), integer()) :: outcome()
  def renew_if_due(module, context, now) do
    case module.sign_in_renewal_due(context) do
      {:due_at, due_at} when now < due_at -> {:not_due, due_at - now}
      {:due_at, _due_at} -> module.renew_sign_in(context)
      {:no_renewal, reason} -> {:no_renewal, reason}
    end
  end
end
