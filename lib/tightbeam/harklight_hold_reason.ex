defmodule Tightbeam.HarklightHoldReason do
  @moduledoc false

  @type t :: :first_open_pending | :pending_open_stopped | :identity_revoked

  @spec from_record(String.t() | nil, 0 | 1, String.t() | nil) :: t() | nil
  def from_record("harklight_first_open_pending", _, _), do: :first_open_pending
  def from_record("harklight_pending_open_stopped", _, _), do: :pending_open_stopped

  # Current writes start with the stable reason code in lastError. Keep the
  # existing representation so an older gateway still honors the stop.
  def from_record(nil, 1, "listener_stopped: reason_code=identity_revoked"),
    do: :identity_revoked

  def from_record(nil, 1, "listener_stopped: reason_code=identity_revoked | " <> _),
    do: :identity_revoked

  def from_record(nil, 1, legacy) when is_binary(legacy) do
    # Match the old SQLite LIKE patterns, including ASCII case folding and
    # the single-character wildcards in the reason code. LIKE stops at NUL.
    [text | _] = :binary.split(legacy, <<0>>)

    if Regex.match?(
         ~r/reason.code=identity.revoked|agent feed closed: revoked/su,
         String.downcase(text, :ascii)
       ),
       do: :identity_revoked
  end

  def from_record(nil, _, _), do: nil

  @spec code(t()) :: String.t()
  def code(:first_open_pending), do: "harklight_first_open_pending"
  def code(:pending_open_stopped), do: "harklight_pending_open_stopped"
  def code(:identity_revoked), do: "harklight_feed_stopped"
end
