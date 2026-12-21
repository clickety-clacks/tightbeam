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

  alias Tightbeam.{Credentials, Gateway, TerminalCredentialFailure}
  alias Tightbeam.HarnessHealth.AccountLogin

  @type outcome ::
          {:no_renewal, String.t()}
          | {:not_due, non_neg_integer()}
          | :renewed
          | {:not_renewed, term()}

  @doc "Whether the proactive renewal flag is on."
  @spec enabled?() :: boolean()
  def enabled?, do: Tightbeam.FeatureFlags.sign_in_renewal?()

  @doc """
  Ask `module` to renew the sign-in `context` names when the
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

  @doc """
  Why a sign-in was not renewed, for the log: the codes its adapter gave.
  Text a harness printed is left out.
  """
  @spec not_renewed_reason(term()) :: String.t()
  def not_renewed_reason(:ok), do: "the renewal ran but left the sign-in unchanged"

  def not_renewed_reason({:error, reason}) do
    case reason_codes(reason) do
      [] -> "no reason code"
      codes -> Enum.join(codes, " ")
    end
  end

  defp reason_codes(code) when is_atom(code) or is_integer(code), do: [to_string(code)]
  defp reason_codes(%{code: code}) when is_binary(code), do: [code]

  defp reason_codes(reason) when is_tuple(reason),
    do: reason |> Tuple.to_list() |> Enum.flat_map(&reason_codes/1)

  defp reason_codes(_reason), do: []

  @doc """
  `sign_in` was just seen working, without a new sign-in: its harness renewed
  it or its provider answered a read with it. Clears every mark that recorded
  it as rejected. `sign_in` is as it was read before that renewal or read.

    * its provider account's rejected mark;
    * for the shared login, the terminal mark in its credential metadata, which
      stands in for that account when there is none;
    * for the shared login, a terminal credential incident on its host and
      harness: the `credential-present` fact a completed sign-in files is filed
      for it, and the incident's own recovery reruns the model list.
  """
  @spec sign_in_works(GenServer.server(), map(), module()) :: :ok
  def sign_in_works(db, %{"host" => host, "harness" => harness, "slot" => slot} = sign_in, module) do
    if sign_in["id"], do: AccountLogin.clear_rejected_login(db, sign_in)

    if slot == "shared" do
      provider = module.credential_provider()

      # Clearing the metadata mark files the fact itself.
      if Credentials.clear_terminal(provider, Credentials.server(host)) != :cleared and
           TerminalCredentialFailure.open?(db, host, harness),
         do: Gateway.credential_present_hook(db, host).(provider)
    end

    :ok
  end
end
