defmodule Tightbeam.MainSession do
  @moduledoc """
  Seeds a user's built-in Main session and retries the Tour Guide first run.

  `POST /api/setup/main-session` calls this for the authenticated device's
  user. An existing Main session is left as it is. A new one is created on the
  gateway's own host, with the route the gateway defaults resolve there, the
  configured default archetype (or "default"), and the display name "Main".
  """

  require Logger
  alias Tightbeam.{DB, Org}

  @doc """
  Ensure `user_id`'s Main session exists, then retry the Tour Guide seed.

  Returns `:ok`, or `{:error, code, message}` when Main cannot be created.
  """
  @spec ensure(GenServer.server(), String.t(), map()) :: :ok | {:error, String.t(), String.t()}
  def ensure(db, user_id, defaults) do
    with :ok <- seed_main_stream(db, user_id, defaults) do
      Tightbeam.FirstRunTour.ensure(db, defaults)
    end
  end

  defp seed_main_stream(db, user_id, defaults) do
    key = Org.personal_session_key(user_id)

    if Org.get(db, key) do
      :ok
    else
      host = Tightbeam.Placement.local_host_name()

      case Tightbeam.Harness.Route.seed(defaults, host) do
        {:ok, route} -> create_main_stream(db, user_id, key, defaults.model, host, route)
        {:error, denial} -> main_seed_failed("route", denial_code(denial))
      end
    end
  end

  defp create_main_stream(db, user_id, key, model, host, route) do
    case DB.transaction(db, fn txn ->
           case DB.Txn.q(txn, "SELECT 1 FROM sessions WHERE sessionKey = ?1", [key]) do
             [[1]] ->
               :ok

             [] ->
               archetype =
                 case DB.Txn.q(
                        txn,
                        "SELECT value FROM org_settings WHERE key = 'default-archetype'"
                      ) do
                   [[configured]] -> configured
                   [] -> "default"
                 end

               Org.create_in_txn(txn, %{
                 session_key: key,
                 display_name: Org.initial_display_name_in_txn(txn, "Main"),
                 kind: "main",
                 is_built_in: true,
                 order_index: 0,
                 owner_user_id: user_id,
                 origin: "user:#{user_id}",
                 archetype: archetype,
                 host: host,
                 harness: route.harness,
                 provider: route.provider,
                 model: model
               })
           end
         end) do
      {:ok, _session} ->
        :ok

      {:error, %Tightbeam.Org.DisplayNameError{} = error} ->
        {:error, error.code, error.message}

      # A concurrent creation of the same session still succeeds; otherwise the
      # failure's class is logged before the generic refusal.
      {:error, %Tightbeam.DB.Error{} = error} ->
        if Org.get(db, key) do
          :ok
        else
          main_seed_failed("create", inspect(error.__struct__))
        end

      {:error, error} ->
        if Org.get(db, key) do
          :ok
        else
          main_seed_failed("create", failure_class(error))
        end
    end
  end

  # Logged server-side only: the fixed phase and a class or refusal code, never
  # the error's message or the session's settings.
  defp main_seed_failed(phase, cause) do
    Logger.warning("personal session seed failed phase=#{phase} cause=#{cause}")
    {:error, "server_error", "could not initialize the personal session"}
  end

  # Route refusals carry a code from a fixed set; the one bare reason the
  # route resolver returns is named, any other is not.
  defp denial_code(%{code: code}) when is_binary(code), do: code
  defp denial_code(:unknown_host), do: "unknown_host"
  defp denial_code(_denial), do: "other"

  # An exception is named by its module, only when that is a loaded exception
  # module (a map can claim any __struct__); a transaction's own atom reason is
  # not named.
  defp failure_class(%{__exception__: true, __struct__: module}) when is_atom(module) do
    if Code.ensure_loaded?(module) and function_exported?(module, :exception, 1),
      do: inspect(module),
      else: "other"
  end

  defp failure_class(_reason), do: "other"
end
