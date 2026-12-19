defmodule Tightbeam.Harness.FailureEvidence do
  @moduledoc false
  require Logger

  # Keep historical text and error-carrier behavior for turns without
  # provider-specific evidence. The selected adapter alone may give its
  # protocol authority or declare that it spent the retry itself.
  alias Tightbeam.{ErrorDiagnostic, Model}

  @redeliverable_failure_classes ~w(auth-dead rate-limit-dead adapter_unavailable model_unavailable task_crash interrupted-outcome-unknown)

  def assess(module, original, context) do
    reason = ErrorDiagnostic.classified(original)
    reason = if context.origin == :compactor, do: compactor_failure_reason(reason), else: reason

    provider = if module, do: module.failure_evidence(reason, context), else: %{}

    class =
      Map.get_lazy(provider, :class, fn ->
        if context.origin == :compactor,
          do: compactor_failure_class(reason),
          else: classify_turn_failure(reason)
      end)

    authoritative? = class == "rate-limit-dead" and Map.get(provider, :authoritative?, false)
    adapter_retry? = Map.get(provider, :adapter_retry?, false)
    account_quota? = Map.get(provider, :account_quota?, false)
    detail = evidence_text(reason)

    assessment = %{
      class: class,
      detail: detail,
      observed_at: context.observed_at,
      authoritative?: authoritative?,
      adapter_retry?: adapter_retry?,
      reset_at: Map.get(provider, :reset_at),
      scope:
        failure_scope(
          context,
          class,
          authoritative? or account_quota?,
          detail,
          reason,
          Map.get(provider, :account_wide?, false)
        ),
      replay_class:
        replay_class(context, class, adapter_retry?, reason, original, Map.has_key?(provider, :class)),
      # Not replayed on its own: the configured model was refused before any
      # request. A provider-account caller can still hold it for another login.
      model_selection_refusal?:
        context.origin != :compactor and
          pre_request_model_selection_refusal?(
            context.stage,
            reason,
            ErrorDiagnostic.of(original)
          )
    }

    if account_quota?,
      do: Map.put(assessment, :account_quota?, true),
      else: assessment
  end

  defp replay_class(%{origin: :compactor}, _, _, _, _, _), do: nil
  defp replay_class(_, _, true, _, _, _), do: nil

  defp replay_class(context, class, false, reason, original, adapter_classed?) do
    unless pre_request_model_selection_refusal?(
             context.stage,
             reason,
             ErrorDiagnostic.of(original)
           ) do
      # A typed error the adapter classed needs no second reading here.
      typed? =
        (adapter_classed? and
           (match?(%{"data" => %{}}, reason) or
              match?(%{"code" => code} when is_integer(code), reason))) or
          typed_redelivery_failure_class(reason) == class

      if class && typed?, do: class, else: "unclassified"
    end
  end

  defp failure_scope(_context, class, _authority, _detail, _reason, _account_wide?)
       when class != "rate-limit-dead",
       do: :account

  defp failure_scope(_context, _class, true, _detail, _reason, _account_wide?), do: :account

  defp failure_scope(%{origin: :compactor, model: model}, _class, false, _detail, reason, _wide?) do
    identity = Model.parse_ref(model)
    if model_named?(rate_limit_message(reason), identity), do: {:model, identity}, else: :account
  end

  defp failure_scope(context, _class, false, detail, reason, account_wide?),
    do: scope(detail, rate_limit_message(reason), context.model, account_wide?)

  # Wake ownership has always followed the persisted presentation error.
  # It is distinct from incident authority and the typed health replay path.
  # "adapter" leaves redelivery to a rate-limit incident. An assessment without
  # a class opens none, whatever the error says, so the sender is told.
  def terminal_retry(error, assessment \\ %{}) do
    case {classify_turn_failure(error), assessment} do
      {"rate-limit-dead", %{adapter_retry?: true, class: nil}} -> "notify"
      {"rate-limit-dead", %{adapter_retry?: true}} -> "adapter"
      {"rate-limit-dead", _} -> "wake"
      _ -> "notify"
    end
  end

  @doc "Classify a terminal turn reason without collapsing auth and rate limiting."
  @spec classify_turn_failure(term()) :: String.t() | nil
  def classify_turn_failure(%{"data" => %{"errorKind" => "rate_limit"}}),
    do: "rate-limit-dead"

  def classify_turn_failure(:task_crash), do: "task_crash"
  def classify_turn_failure({:task_crash, _}), do: "task_crash"
  def classify_turn_failure(:interrupted_outcome_unknown), do: "interrupted-outcome-unknown"

  def classify_turn_failure({:interrupted_outcome_unknown, _}),
    do: "interrupted-outcome-unknown"

  def classify_turn_failure(%{code: code})
      when code in ["adapter_unavailable", "model_unavailable"],
      do: code

  def classify_turn_failure(%{"code" => code})
      when code in ["adapter_unavailable", "model_unavailable"],
      do: code

  def classify_turn_failure(reason) do
    evidence = reason |> evidence_text() |> String.downcase()

    cond do
      contains_any?(evidence, [
        "interrupted: outcome unknown",
        "interrupted-outcome-unknown",
        "outcome unknown"
      ]) ->
        "interrupted-outcome-unknown"

      contains_any?(evidence, ["task_crash", "turn task crash", "turn-task-crash"]) ->
        "task_crash"

      contains_any?(evidence, [
        "model_unavailable",
        "model unavailable",
        "model is not available",
        "unknown model",
        "unsupported model"
      ]) ->
        "model_unavailable"

      contains_any?(evidence, [
        "adapter_unavailable",
        "adapter unavailable",
        "adapter for ",
        "coordinator_unavailable",
        "adapter boot",
        "adapter died",
        "adapter is degraded",
        "noproc"
      ]) ->
        "adapter_unavailable"

      contains_any?(evidence, [
        "rate limit",
        "rate_limit",
        "ratelimit",
        "too many requests",
        "quota exceeded",
        "quota reached",
        "usage limit",
        "weekly limit",
        "http 429",
        "status 429",
        "\"status\":429",
        "\"status_code\":429",
        "\"statuscode\":429",
        "status_code\" => 429",
        "statuscode\" => 429"
      ]) ->
        "rate-limit-dead"

      contains_any?(evidence, [
        "auth expired",
        "authentication expired",
        "authentication failed",
        "authentication required",
        "invalid token",
        "expired token",
        "token expired",
        "token revoked",
        "unauthorized",
        "unauthenticated",
        "http 401",
        "status 401",
        "\"status\":401",
        "\"status_code\":401",
        "\"statuscode\":401",
        "status_code\" => 401",
        "statuscode\" => 401"
      ]) ->
        "auth-dead"

      true ->
        nil
    end
  end

  # Health classification retains legacy text fallback for incident diagnosis.
  # A replay uses the typed class only when it matches that diagnosis; otherwise
  # the terminal failure takes the bounded unclassified-recovery path. Assistant
  # output never reaches this function.
  defp typed_redelivery_failure_class(:task_crash), do: "task_crash"
  defp typed_redelivery_failure_class({:task_crash, _}), do: "task_crash"

  defp typed_redelivery_failure_class(:interrupted_outcome_unknown),
    do: "interrupted-outcome-unknown"

  defp typed_redelivery_failure_class({:interrupted_outcome_unknown, _}),
    do: "interrupted-outcome-unknown"

  defp typed_redelivery_failure_class({:adapter_unavailable, _}), do: "adapter_unavailable"
  defp typed_redelivery_failure_class(:adapter_unavailable), do: "adapter_unavailable"
  defp typed_redelivery_failure_class(:model_unavailable), do: "model_unavailable"

  defp typed_redelivery_failure_class(%{code: code} = reason)
       when code in ["adapter_unavailable", "model_unavailable"],
       do: classify_turn_failure(reason)

  defp typed_redelivery_failure_class(%{"code" => code} = reason)
       when code in ["adapter_unavailable", "model_unavailable"],
       do: classify_turn_failure(reason)

  defp typed_redelivery_failure_class(%{"status" => status} = reason)
       when status in [401, 429],
       do: classify_turn_failure(reason)

  defp typed_redelivery_failure_class(%{status: status} = reason)
       when status in [401, 429],
       do: classify_turn_failure(reason)

  defp typed_redelivery_failure_class(%{"status_code" => status} = reason)
       when status in [401, 429],
       do: classify_turn_failure(reason)

  defp typed_redelivery_failure_class(%{status_code: status} = reason)
       when status in [401, 429],
       do: classify_turn_failure(reason)

  defp typed_redelivery_failure_class(%{"statusCode" => status} = reason)
       when status in [401, 429],
       do: classify_turn_failure(reason)

  defp typed_redelivery_failure_class(%{statusCode: status} = reason)
       when status in [401, 429],
       do: classify_turn_failure(reason)

  defp typed_redelivery_failure_class(%{"data" => %{"errorKind" => "rate_limit"}}),
    do: "rate-limit-dead"

  defp typed_redelivery_failure_class(%{"message" => message, "data" => data} = reason)
       when is_binary(message) and is_map(data) do
    case classify_turn_failure(reason) do
      # This class is admitted only from the protocol's typed carrier above.
      # Text inside a generic error map is not enough to authorize a replay.
      "interrupted-outcome-unknown" -> nil
      failure_class when failure_class in @redeliverable_failure_classes -> failure_class
      _ -> nil
    end
  end

  defp typed_redelivery_failure_class(_reason), do: nil

  defp rate_limit_message(reason) when is_binary(reason), do: reason

  defp rate_limit_message(reason) when is_map(reason) do
    data = reason["data"] || reason[:data]

    [reason["message"] || reason[:message] | rate_limit_details(data)]
    |> Enum.filter(&is_binary/1)
    |> Enum.join(" ")
  end

  defp rate_limit_message(_reason), do: ""

  defp rate_limit_details(data) when is_map(data),
    do: [data["message"] || data[:message], data["details"] || data[:details]]

  defp rate_limit_details(data), do: [data]

  defp pre_request_model_selection_refusal?(:session, reason, diagnostic) do
    selection_reason = model_application_reason(reason)
    failure_class = classify_turn_failure(selection_reason)

    model_phase? =
      match?({:model_apply_failed, _}, reason) or match?(%{"phase" => "model"}, diagnostic)

    # Model application can fail because the adapter or provider is down.
    # Those failures still need recovery, even when the phase is model selection.
    if failure_class in [
         "auth-dead",
         "rate-limit-dead",
         "adapter_unavailable",
         "task_crash",
         "interrupted-outcome-unknown"
       ] do
      false
    else
      failure_class == "model_unavailable" or
        (model_phase? and model_selection_response?(selection_reason)) or
        model_refusal_text?(selection_reason)
    end
  end

  defp pre_request_model_selection_refusal?(_failed_stage, _reason, _diagnostic), do: false

  defp model_application_reason({:model_apply_failed, reason}),
    do: model_application_reason(reason)

  defp model_application_reason(reason), do: reason

  # Invalid params identifies a rejected model-selection request. Other codes,
  # including authentication-required (-32000), need model-specific evidence.
  defp model_selection_response?(%{"code" => -32_602}), do: true
  defp model_selection_response?(%{code: -32_602}), do: true
  defp model_selection_response?(_reason), do: false

  defp model_refusal_text?(%{"message" => message}) when is_binary(message),
    do: model_refusal_text?(message)

  defp model_refusal_text?(%{message: message}) when is_binary(message),
    do: model_refusal_text?(message)

  defp model_refusal_text?(reason) do
    evidence = reason |> evidence_text() |> String.downcase()

    contains_any?(evidence, [
      "model_unavailable",
      "model unavailable",
      "model is not available",
      "unknown model",
      "unsupported model",
      "invalid value for config option model"
    ]) or Regex.match?(~r/\bmodel(?:\s+['"][^'"]+['"])?\s+not found\b/, evidence)
  end

  defp compactor_failure_reason({stage, reason})
       when stage in [
              :session_create_failed,
              :prompt_failed,
              :session_close_failed,
              :mode_apply_failed,
              :model_apply_failed
            ],
       do: compactor_failure_reason(reason)

  defp compactor_failure_reason({:session_prepare_failed, reason, _id, _cleanup}),
    do: compactor_failure_reason(reason)

  defp compactor_failure_reason({:timeout_cleanup_failed, _}), do: :timeout

  defp compactor_failure_reason(reason), do: reason

  defp compactor_failure_class(:timeout), do: "adapter_unavailable"
  defp compactor_failure_class({:adapter_unavailable, _}), do: "adapter_unavailable"
  defp compactor_failure_class(:route_unavailable), do: "adapter_unavailable"

  defp compactor_failure_class(%{"code" => 429}), do: "rate-limit-dead"
  defp compactor_failure_class(%{code: 429}), do: "rate-limit-dead"
  defp compactor_failure_class({:http_status, 429}), do: "rate-limit-dead"
  defp compactor_failure_class(reason), do: classify_turn_failure(reason)

  defp contains_any?(text, patterns), do: Enum.any?(patterns, &String.contains?(text, &1))

  def evidence_text(evidence) when is_binary(evidence), do: evidence

  def evidence_text(evidence) do
    try do
      JSON.encode!(evidence)
    rescue
      error ->
        unless match?(%Protocol.UndefinedError{protocol: JSON.Encoder}, error) do
          Logger.warning(
            "Harness failure evidence JSON encoding failed: #{ErrorDiagnostic.log_summary(:error, error)}"
          )
        end

        inspect(evidence, limit: 50, printable_limit: 4_000)
    end
  end

  # Wording of plan, usage and quota limits. These are account-wide even when a
  # typed provider error carries them with the same kind as a request-rate 429.
  # A provider's own phrases belong to its adapter (`:account_wide?`).
  @account_wide_markers [
    "usage limit",
    "session limit",
    "hour limit",
    "daily limit",
    "weekly limit",
    "monthly limit",
    "quota exceeded",
    "quota_exceeded",
    "quota reached",
    "limit reached"
  ]

  # A stated reset time ("resets 6:30pm (UTC)") or relative reset countdown
  # ("resets in 27m52s") belongs to a plan window.
  @plan_reset ~r/\bresets(?:\s+(?:[a-z]{3}\s+\d|\d)|[ \t]+in[ \t]+(?:\d+(?:\.\d+)?(?:ms|[dhms])(?![a-z])(?:[ \t]+(?=\d))?)+(?![a-z0-9]|[ \t]+\d|\.\d))/

  @doc """
  The scope of a `rate-limit-dead` failure on a turn that ran on `model`.

  A request-rate limit or a limit explicitly scoped to the turn's model
  returns `{:model, model}`. Plan and usage evidence returns `:account`.
  """
  @spec scope(String.t(), String.t() | nil) :: {:model, String.t()} | :account
  def scope(evidence, model), do: scope(evidence, evidence, model)

  @doc false
  def scope(evidence, message, model, account_wide? \\ false)

  def scope(_evidence, _message, model, _account_wide?) when not is_binary(model) or model == "",
    do: :account

  def scope(evidence, message, model, account_wide?)
      when is_binary(evidence) and is_binary(message) do
    text = String.downcase(evidence)

    cond do
      names_model?(String.downcase(message), model) -> {:model, model}
      account_wide? -> :account
      Enum.any?(@account_wide_markers, &String.contains?(text, &1)) -> :account
      Regex.match?(@plan_reset, text) -> :account
      true -> {:model, model}
    end
  end

  def scope(_evidence, _message, _model, _account_wide?), do: :account

  defp names_model?(text, model) do
    model = String.downcase(model)

    [model, family_token(model)]
    |> Enum.filter(&(is_binary(&1) and String.length(&1) >= 4))
    |> Enum.any?(&limit_names?(text, &1, "\\b", "\\b"))
  end

  defp family_token(model) do
    # The family is a word inside the model id after its leading vendor word,
    # for example "opus" in an "<vendor>-opus-5-5" id.
    case String.split(model, ["-", "_", "."], trim: true) do
      [_vendor | rest] -> Enum.find(rest, &Regex.match?(~r/\A[a-z]+\z/, &1))
      _ -> nil
    end
  end

  defp limit_names?(text, name, left, right) do
    qualifier = left <> Regex.escape(name) <> right

    Regex.match?(
      ~r/#{qualifier}(?:['’]s)?\s+(?:(?:model|session|hourly|daily|weekly|monthly|usage|rate|request)\s+)*(?:limit|quota)\b|\b(?:limit|quota)(?:\s+(?:reached|exceeded))?\s+(?:for|on)\s+(?:the\s+)?#{qualifier}/u,
      text
    )
  end

  @doc "True only when provider wording explicitly names the attempted model or its family."
  @spec model_named?(String.t(), Model.t()) :: boolean()
  def model_named?(message, %Model{} = model) when is_binary(message) do
    text = String.downcase(message)
    family = String.downcase(model.family)
    ref = model |> Model.to_ref() |> String.downcase()

    # A word boundary alone would also accept the prefix of a longer model ID.
    # A final period is punctuation unless another identifier segment follows.
    [ref, family, family_token(family)]
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.uniq()
    |> Enum.any?(&limit_names?(text, &1, "(?<![\\w./-])", "(?![\\w/\\[-]|\\.\\w)"))
  end

  def model_named?(_message, _model), do: false
end
