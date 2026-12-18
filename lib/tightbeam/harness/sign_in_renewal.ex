defmodule Tightbeam.Harness.SignInRenewal do
  @moduledoc """
  Renews a harness sign-in before it expires, by asking the harness to renew it.

  A harness renews its own sign-in only while it runs, so on a host where it
  sits idle long enough its access token ages out and the next check reads the
  sign-in as rejected. Each harness that has a supported way to renew offers a
  plan through `c:Tightbeam.Harness.sign_in_renewal/1`; a harness without one
  offers none and is left alone.

  Tightbeam never opens the sign-in file. It reads only the file's
  modification time, which the harness moves forward each time it renews, to
  tell when a renewal is due and whether a requested one happened.

  Behind the `TIGHTBEAM_SIGN_IN_RENEWAL` flag.
  """

  alias Tightbeam.Harness.Support

  @type outcome ::
          :unsupported
          | :no_credential
          | {:not_due, non_neg_integer()}
          | :renewed
          | {:not_renewed, term()}

  @doc "Whether the proactive renewal flag is on."
  @spec enabled?() :: boolean()
  def enabled?, do: Tightbeam.FeatureFlags.read(:sign_in_renewal) == true

  @doc "Whether `module` offers a sign-in renewal."
  @spec supported?(module()) :: boolean()
  def supported?(module) do
    Code.ensure_loaded!(module)
    function_exported?(module, :sign_in_renewal, 1)
  end

  @doc """
  Renew `module`'s sign-in on the host `probe` names when its last renewal is
  older than the harness allows. `now` is wall-clock milliseconds.

  `:renewed` means the harness rewrote its sign-in file in answer to the
  request; `{:not_renewed, reason}` means the request was made or refused and
  the file did not change; `{:not_due, ms}` gives the time left before the
  renewal is due.
  """
  @spec renew_if_due(module(), map(), integer()) :: outcome()
  def renew_if_due(module, probe, now) do
    with true <- supported?(module),
         {:ok, plan} <- module.sign_in_renewal(probe),
         {:ok, renewed_at} <- modified_at(probe, plan.credential) do
      due_at = renewed_at + plan.renew_after_ms

      if now < due_at do
        {:not_due, due_at - now}
      else
        result = plan.renew.()

        case modified_at(probe, plan.credential) do
          {:ok, after_at} when after_at > renewed_at -> :renewed
          _ -> {:not_renewed, result}
        end
      end
    else
      false -> :unsupported
      :none -> :unsupported
      :missing -> :no_credential
    end
  end

  # Modification time in milliseconds, read on the host that owns the file.
  defp modified_at(%{host_config: %{ssh: ssh}} = probe, path) when is_binary(ssh) do
    sh = Map.get(probe.options, :sh, &Support.system_cmd_out/1)
    quoted = Support.shell_quote(path)

    script =
      "test -f #{quoted} && test ! -L #{quoted} && " <>
        "{ stat -c %Y #{quoted} 2>/dev/null || stat -f %m #{quoted}; }"

    case sh.(Support.catalog_probe_argv(ssh, script)) do
      {output, 0} ->
        case Integer.parse(String.trim(output)) do
          {seconds, ""} -> {:ok, seconds * 1000}
          _ -> :missing
        end

      _ ->
        :missing
    end
  end

  defp modified_at(_probe, path) do
    case File.lstat(path, time: :posix) do
      {:ok, %File.Stat{type: :regular, mtime: seconds}} -> {:ok, seconds * 1000}
      _ -> :missing
    end
  end
end
