defmodule Tightbeam.SatelliteWriterLock do
  @moduledoc """
  Remembers satellites whose CLI rejected the launch `--writer-lock` option.

  A satellite CLI older than that option fails the launch with a command
  version mismatch. Once seen, later launches on that host omit the lock so
  turning provider accounts on does not stop the satellite from launching. The
  memory lasts until the gateway restarts; the next launch re-learns it.
  """
  require Logger

  @doc "Record that a satellite's CLI rejected the launch `--writer-lock` option."
  @spec mark_unsupported(String.t()) :: :ok
  def mark_unsupported(host) when is_binary(host) do
    unless unsupported?(host) do
      Logger.warning(
        "satellite #{host} CLI does not support the launch writer lock; " <>
          "launching there without it. Upgrade the satellite CLI for full account safety."
      )

      :persistent_term.put({__MODULE__, host}, true)
    end

    :ok
  end

  @spec unsupported?(String.t()) :: boolean()
  def unsupported?(host), do: :persistent_term.get({__MODULE__, host}, false)

  @doc false
  def clear(host), do: :persistent_term.erase({__MODULE__, host}) && :ok
end
