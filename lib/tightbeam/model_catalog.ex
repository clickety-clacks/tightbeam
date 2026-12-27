defmodule Tightbeam.ModelCatalog do
  @moduledoc """
  Asynchronously derived model inventory, keyed by `{host, harness}`.

  Credentials are host-local by design, so entitlements are host-local, so a
  catalog is a fact about ONE host's account — and about the KIND of credential
  that host holds, since the two kinds read different routes with different
  entitlements. A satellite on an API key and a gateway on a subscription derive
  genuinely different catalogs, and neither is a stale copy of the other. It used to be derived once, on the
  gateway, from the gateway's credential, and then applied to every host — which
  validated a spawn against the gateway account while the turn ran under the
  target host's (#88). Facts about a host are established on that host.

  The keys are `Placement.hosts/1` x `Harness.all/0`, re-enumerated on every
  refresh pass, so a host assimilated after boot gets its entries without a
  restart. Freshness, TTL, and degraded reasons are per entry: an unreachable
  host degrades only its own.

  The server owns only cached data and freshness metadata. Provider I/O always
  runs in separate tasks, so readers return cached (or empty) state immediately.
  """

  use GenServer
  require Logger

  alias Tightbeam.{
    Credentials,
    ErrorDiagnostic,
    Harness,
    Id,
    Model,
    Placement,
    ProviderAccountRows,
    ProviderAccounts,
    TerminalCredentialFailure,
    Unroutable
  }

  alias Tightbeam.Harness.SignInRenewal

  @default_ttl_ms :timer.minutes(15)
  @credential_retry_ms :timer.seconds(60)
  # The earliest a renewal of one sign-in is asked for again after the last
  # request, whatever it did. A renewal that worked moves the sign-in file
  # forward and is not due again for days; one that did not is asked for again
  # on the hour rather than on every catalog pass.
  @sign_in_renewal_retry_ms :timer.hours(1)

  @type freshness :: :fresh | :stale
  @type usable_health :: freshness() | {:incomplete, freshness(), pos_integer()}
  @type health :: usable_health() | {:unavailable, term()}
  @type key :: {host :: String.t(), harness :: String.t()}
  @typedoc """
  One vendor model on one host, as fields. `family` and `context` are the
  vendor's (`claude-fable-5`, `1m`); `efforts` is what Tightbeam may ask of it.
  Capabilities live here rather than folded into an identity.
  """
  @type entry :: %{
          family: String.t(),
          context: String.t() | nil,
          display_name: String.t(),
          efforts: [String.t()],
          max_input_tokens: non_neg_integer() | nil,
          capabilities: map(),
          provider: atom()
        }

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "Return every cached `{host, harness}` inventory without performing provider I/O."
  @spec get(GenServer.server()) :: %{key() => [entry()]}
  def get(server \\ __MODULE__) do
    case safe_call(server, :get) do
      {:ok, inventories} -> inventories
      :unavailable -> %{}
    end
  end

  @doc "Return the cached entries and health for every inventory from one snapshot."
  @spec snapshot(GenServer.server()) :: %{key() => {[entry()], health()}}
  def snapshot(server \\ __MODULE__) do
    case safe_call(server, :snapshot) do
      {:ok, inventories} -> inventories
      :unavailable -> %{}
    end
  end

  @doc "Return one host's cached harness inventory and its freshness and completeness health."
  @spec get(String.t(), String.t(), GenServer.server()) :: {[entry()], health()}
  def get(host, harness, server) when is_binary(host) and is_binary(harness) do
    _ = Harness.parse!(harness)

    case safe_call(server, {:get, {host, harness}}) do
      {:ok, answer} -> answer
      :unavailable -> {[], {:unavailable, :catalog_not_started}}
    end
  end

  @doc "Return the cached `%{harness => entries}` inventories for one host."
  @spec host_inventories(String.t(), GenServer.server()) :: %{String.t() => [entry()]}
  def host_inventories(host, server \\ __MODULE__) when is_binary(host) do
    server
    |> get()
    |> Enum.reduce(Map.new(harness_names(), &{&1, []}), fn
      {{^host, harness}, entries}, acc -> Map.put(acc, harness, entries)
      _other, acc -> acc
    end)
  end

  @doc """
  Return the catalog entry for a selection's family and context on a host, and
  the inventory health used. The effort is not consulted — the entry is what
  says which efforts exist.
  """
  @spec entry(String.t(), String.t(), Model.t(), GenServer.server()) ::
          {entry() | nil, health()}
  def entry(host, harness, %Model{} = model, server \\ __MODULE__)
      when is_binary(host) and is_binary(harness) do
    {entries, health} = get(host, harness, server)
    {Enum.find(entries, &names_same_model?(&1, model)), health}
  end

  @typedoc "A routed selection: which harness runs it, on whose grant, and the entry that says so."
  @type routed :: %{
          harness: String.t(),
          provider: String.t(),
          entry: entry(),
          health: usable_health()
        }

  @doc """
  THE ONE ANSWER to "can this selection be routed on this host, and if not why".

  Routability is a question about the WHOLE fleet on a host — one harness tiering
  a model says nothing while another offers it untiered — so this gathers every
  usable cached entry naming the model BEFORE anything is refused. A second gate
  deciding the same thing from a narrower view is what refused a valid untiered
  ruling on the strength of the first tiered entry it happened to find.

  This is a READ of the already-cached catalog. It starts nothing, waits on
  nothing, and does no provider I/O, so it can sit on the prompt path.
  """
  @spec route(String.t(), Model.t()) :: {:ok, routed()} | {:error, Unroutable.t()}
  def route(host, %Model{} = selection) when is_binary(host),
    do: route(host, selection, __MODULE__)

  @doc """
  The same answer for ONE harness: what that harness's catalog on that host says
  about this selection. `route/2` is a fold over this — one derivation, two
  quantifiers.

  A populated inventory can route while stale: those cached entitlements remain
  usable during a refresh outage, and the routed answer carries `health: :stale`
  so its caller can surface the degradation. Only an empty or unavailable
  inventory refuses as `:no_catalog`.
  """
  @spec route(String.t(), String.t(), Model.t()) :: {:ok, routed()} | {:error, Unroutable.t()}
  @spec route(String.t(), Model.t(), GenServer.server()) ::
          {:ok, routed()} | {:error, Unroutable.t()}
  # Two shapes at one arity, told apart by what the second argument IS: a harness
  # is a name, a selection is a struct. No default arguments, because a defaulted
  # server on the fold would collide with the per-harness form and leave one of
  # the two spellings raising instead of routing.
  def route(host, %Model{} = selection, server) when is_binary(host) do
    answers = Enum.map(harness_names(), &{&1, route(host, &1, selection, server)})
    routable = for {_harness, {:ok, routed}} <- answers, do: routed

    # A model a harness serves with its own sign-in runs there. One that borrows
    # the sign-in is an alternative to name, never a reason to refuse the model.
    case prefer_sign_in_owners(routable) do
      [routed] -> {:ok, routed}
      [] -> {:error, fold_refusals(host, selection, answers)}
      _many -> {:error, ambiguous(host, selection, answers)}
    end
  end

  def route(host, harness, %Model{} = selection) when is_binary(host) and is_binary(harness),
    do: route(host, harness, selection, __MODULE__)

  defp prefer_sign_in_owners(routable) do
    case Enum.reject(routable, &Harness.borrows_sign_ins?(Harness.parse!(&1.harness))) do
      [] -> routable
      owners -> owners
    end
  end

  @doc "One harness's answer, against a named catalog server."
  @spec route(String.t(), String.t(), Model.t(), GenServer.server()) ::
          {:ok, routed()} | {:error, Unroutable.t()}
  def route(host, harness, %Model{} = selection, server)
      when is_binary(host) and is_binary(harness) do
    {entries, health} = get(host, harness, server)
    entry = Enum.find(entries, &names_same_model?(&1, selection))

    refuse = fn cause, offered ->
      {:error,
       %Unroutable{
         cause: cause,
         host: host,
         harness: harness,
         selection: selection,
         health: [{harness, health}],
         offered: offered
       }}
    end

    cond do
      entries == [] or match?({:unavailable, _reason}, health) ->
        refuse.(:no_catalog, [])

      is_nil(entry) ->
        refuse.(:family_absent, offers(harness, entries))

      offers_effort?(entry, selection.effort) ->
        {:ok,
         %{
           harness: harness,
           provider: Atom.to_string(entry.provider),
           entry: entry,
           health: health
         }}

      is_nil(selection.effort) ->
        refuse.(:needs_effort, offers(harness, [entry]))

      true ->
        refuse.(:effort_not_offered, offers(harness, [entry]))
    end
  end

  # Which refusal the fleet gives when nothing routed. A cause that names the
  # model as PRESENT wins: one harness having it and only tiering it wrong is
  # the true story, and "not in any inventory" would be a lie about a model the
  # reader can see in the catalog.
  defp fold_refusals(host, selection, answers) do
    refusals = for {_harness, {:error, unroutable}} <- answers, do: unroutable
    health = Enum.flat_map(refusals, & &1.health)
    named = Enum.filter(refusals, &(&1.cause in [:needs_effort, :effort_not_offered]))

    {cause, offered} =
      cond do
        # Named refusals cannot disagree about WHICH effort cause they are:
        # `route/3` decides that from the selection, which is the same on every
        # harness. So folding them is a union of what they offer, not a vote.
        named != [] ->
          {if(is_nil(selection.effort), do: :needs_effort, else: :effort_not_offered),
           Enum.flat_map(named, & &1.offered)}

        Enum.all?(refusals, &(&1.cause == :no_catalog)) ->
          {:no_catalog, []}

        true ->
          {:family_absent, Enum.flat_map(refusals, & &1.offered)}
      end

    %Unroutable{
      cause: cause,
      host: host,
      harness: nil,
      selection: selection,
      health: health,
      offered: offered
    }
  end

  defp ambiguous(host, selection, answers) do
    %Unroutable{
      cause: :ambiguous,
      host: host,
      harness: nil,
      selection: selection,
      health: consulted_health(answers),
      offered:
        for(
          {_harness, {:ok, routed}} <- answers,
          do: %{harness: routed.harness, entry: routed.entry}
        )
    }
  end

  # A routed answer carries the health it used; a refused one carries that same
  # health on the refusal.
  defp consulted_health(answers) do
    Enum.flat_map(answers, fn
      {harness, {:ok, routed}} -> [{harness, routed.health}]
      {_harness, {:error, unroutable}} -> unroutable.health
    end)
  end

  defp offers(harness, entries), do: Enum.map(entries, &%{harness: harness, entry: &1})

  @doc """
  A catalog entry as prose, for a refusal that has to say what IS available.
  Harness-agnostic; it describes the provider-derived inventory entry unchanged.
  """
  @spec describe_entry(entry()) :: String.t()
  def describe_entry(entry) do
    qualifiers =
      [
        entry.context && "context #{entry.context}",
        entry.efforts != [] && "efforts: #{Enum.join(entry.efforts, "|")}"
      ]
      |> Enum.filter(&is_binary/1)

    case qualifiers do
      [] -> entry.family
      parts -> "#{entry.family} (#{Enum.join(parts, ", ")})"
    end
  end

  @doc "Whether a catalog entry names the same vendor model as a selection."
  @spec names_same_model?(entry(), Model.t()) :: boolean()
  def names_same_model?(entry, %Model{} = model),
    do: entry.family == model.family and entry.context == model.context

  @doc """
  Whether an entry offers a reasoning level. The ENTRY is the authority on what
  may be asked of a model: one with tiers requires a level, one with none
  refuses one. Every caller that completes a selection asks here, so no second
  copy of the rule can drift.
  """
  @spec offers_effort?(entry(), String.t() | nil) :: boolean()
  def offers_effort?(%{efforts: []}, effort), do: is_nil(effort)
  def offers_effort?(%{efforts: efforts}, effort), do: effort in efforts

  @doc """
  The wired edge from a credential commit (O4/I5): re-recognize NOW that a
  credential became present for `{host, provider}`, re-deriving the catalog for
  every harness that spends `provider` on `host` without waiting for the TTL.
  World-state stays the authority the re-derivation re-reads; this fact is only
  the injector that says "re-recognize now."
  """
  @spec credential_present(String.t(), atom(), GenServer.server()) :: :ok
  def credential_present(host, provider, server \\ __MODULE__)
      when is_binary(host) and is_atom(provider) do
    GenServer.cast(server, {:credential_present, host, provider})
  end

  @doc false
  def account_changed(host, harness, server \\ __MODULE__),
    do: GenServer.cast(server, {:account_changed, host, harness})

  @doc "Consume one committed credential transition through the durable recovery owner."
  @spec credential_transition(String.t(), atom(), pos_integer(), GenServer.server()) :: :ok
  def credential_transition(host, provider, fact_id, server \\ __MODULE__)
      when is_binary(host) and is_atom(provider) and is_integer(fact_id) and fact_id > 0 do
    GenServer.cast(server, {:credential_transition, host, provider, fact_id})
  end

  @impl true
  def init(opts) do
    state = %{
      base_dir: Keyword.fetch!(opts, :base_dir),
      db: Keyword.get(opts, :db),
      terminal_incidents: Keyword.get(opts, :terminal_incidents),
      terminal_open: Keyword.get(opts, :terminal_open, &TerminalCredentialFailure.open/2),
      hosts: Keyword.get(opts, :hosts),
      ttl_ms: Keyword.get(opts, :ttl_ms, @default_ttl_ms),
      now: Keyword.get(opts, :now, fn -> System.monotonic_time(:millisecond) end),
      options: Map.new(opts),
      credential_status: Keyword.get(opts, :credential_status, &default_credential_status/2),
      credential_kind: Keyword.get(opts, :credential_kind, &default_credential_kind/2),
      entries: %{},
      versions: %{},
      sign_in_renewal_retry_at: %{},
      sign_in_renewal_enabled?:
        Keyword.get_lazy(opts, :sign_in_renewal_enabled?, &SignInRenewal.enabled?/0),
      on_sign_in_renewed: Keyword.get(opts, :on_sign_in_renewed, &default_sign_in_renewed/3),
      owner: self(),
      background: nil,
      pending: :queue.new()
    }

    send(self(), :refresh_tick)
    if state.db, do: send(self(), :resume_terminal_recoveries)
    {:ok, state}
  end

  @impl true
  def handle_call(:get, _from, state) do
    {:reply, Map.new(state.entries, fn {key, cache} -> {key, cache.entries} end),
     enqueue_background({:info, :refresh_due}, state)}
  end

  def handle_call(:snapshot, _from, state) do
    now = now_ms(state)

    inventories =
      Map.new(state.entries, fn {key, cache} ->
        {key, {cache.entries, health(cache, now, state.ttl_ms)}}
      end)

    {:reply, inventories, enqueue_background({:info, :refresh_due}, state)}
  end

  def handle_call({:get, key}, _from, state) do
    answer =
      case state.entries[key] do
        nil -> {[], {:unavailable, {:host_not_configured, elem(key, 0)}}}
        cache -> {cache.entries, health(cache, now_ms(state), state.ttl_ms)}
      end

    {:reply, answer, enqueue_background({:info, :refresh_due}, state)}
  end

  @impl true
  def handle_cast({:credential_transition, host, provider, _fact_id} = message, state) do
    state =
      Enum.reduce(credential_keys(host, provider), state, fn key, acc ->
        acc
        |> put_in([:entries, key], Map.put(new_cache(), :reason, :credential_transition_pending))
        |> update_in([:versions, key], &((&1 || 0) + 1))
      end)

    {:noreply, enqueue_background({:cast, message}, state)}
  end

  def handle_cast(message, state), do: {:noreply, enqueue_background({:cast, message}, state)}

  @impl true
  def handle_info(:refresh_tick, state) do
    Process.send_after(self(), :refresh_tick, state.ttl_ms)

    case state.background do
      {pid, _ref, _event, _versions, started_at} ->
        if now_ms(state) - started_at > state.ttl_ms, do: Process.exit(pid, :kill)

      nil ->
        :ok
    end

    {:noreply, enqueue_background({:info, :refresh_due}, state)}
  end

  def handle_info(
        {pid, {:noreply, updated}},
        %{background: {pid, ref, _event, versions, _started_at}} = state
      ) do
    Process.demonitor(ref, [:flush])

    entries =
      Enum.reduce(state.versions, updated.entries, fn {key, version}, entries ->
        if version == Map.get(versions, key, 0),
          do: entries,
          else: Map.put(entries, key, Map.fetch!(state.entries, key))
      end)

    updated = %{
      updated
      | entries: entries,
        versions: state.versions,
        background: nil,
        pending: state.pending
    }

    {:noreply, next_background(updated)}
  end

  def handle_info(
        {:DOWN, ref, :process, pid, reason},
        %{background: {pid, ref, event, _, _started_at}} = state
      ) do
    Logger.warning("model catalog background work failed: #{inspect(reason)}")
    state = %{state | background: nil}

    case event do
      {:info, :resume_terminal_recoveries} ->
        Process.send_after(self(), :resume_terminal_recoveries, state.ttl_ms)

      {:cast, {:credential_transition, _, _, _} = message} ->
        Process.send_after(self(), {:"$gen_cast", message}, state.ttl_ms)

      _ ->
        :ok
    end

    {:noreply, next_background(state)}
  end

  def handle_info({:catalog_result, key, version, message}, state) do
    if Map.get(state.versions, key, 0) == version do
      {:noreply, enqueue_background({:info, {:catalog_result, key, version, message}}, state)}
    else
      log_superseded_refresh_failure(message)
      {:noreply, state}
    end
  end

  def handle_info({:sign_in_renewal_asked, _key, _retry_at} = message, state),
    do: {:noreply, enqueue_background({:info, message}, state)}

  def handle_info(message, state) when message in [:refresh_due, :resume_terminal_recoveries],
    do: {:noreply, enqueue_background({:info, message}, state)}

  def handle_info(message, state) do
    Logger.warning("model catalog ignored unexpected message: #{inspect(message)}")
    {:noreply, state}
  end

  # Keep database and host work off the reader process. Entry versions prevent
  # an older refresh snapshot from overwriting a credential invalidation.
  defp enqueue_background(event, state) do
    if event == {:info, :refresh_due} and
         :queue.member(event, state.pending) do
      state
    else
      next_background(%{state | pending: :queue.in(event, state.pending)})
    end
  end

  defp next_background(%{background: ref} = state) when not is_nil(ref), do: state

  defp next_background(state) do
    case :queue.out(state.pending) do
      {:empty, _} ->
        state

      {{:value, event}, pending} ->
        snapshot = %{state | pending: :queue.new()}
        owner = self()

        {pid, ref} =
          spawn_monitor(fn ->
            result =
              case event do
                {:cast, message} -> background_cast(message, snapshot)
                {:info, message} -> background_info(message, snapshot)
              end

            send(owner, {self(), result})
          end)

        %{state | background: {pid, ref, event, state.versions, now_ms(state)}, pending: pending}
    end
  end

  # The RHS of the credential-present recognition (O4/I5): re-derive the catalog
  # for every harness that spends `provider` on `host`, NOW, reading current
  # world-state. Pi also consumes named local providers; the other harnesses
  # retain their single-provider association.
  defp background_cast({:credential_present, host, provider}, state) do
    keys = credential_keys(host, provider)

    {:noreply, Enum.reduce(keys, state, &force_rederive(&2, &1))}
  end

  defp background_cast({:account_changed, host, harness}, state),
    do: {:noreply, Enum.reduce(account_keys(host, harness), state, &force_rederive(&2, &1))}

  defp background_cast({:credential_transition, host, provider, fact_id}, state) do
    keys = credential_keys(host, provider)

    claims =
      if state.db do
        state.db
        |> TerminalCredentialFailure.claim_recoveries(fact_id)
        |> Map.new(&{{&1.host, &1.harness}, &1})
      else
        %{}
      end

    state =
      Enum.reduce(keys, state, fn key, acc ->
        case Map.get(claims, key) do
          nil -> force_rederive(acc, key)
          claim -> start_recovery(acc, claim)
        end
      end)

    {:noreply, state}
  end

  # A harness that borrows the account's sign-in lists its models too.
  defp account_keys(host, harness) do
    provider = Harness.parse!(harness).credential_provider()

    [
      {host, harness}
      | Enum.filter(credential_keys(host, provider), fn {_host, name} ->
          Harness.borrows_sign_ins?(Harness.parse!(name))
        end)
    ]
  end

  defp credential_keys(host, provider) do
    for harness <- harness_names(),
        catalog_uses_provider?(Harness.parse!(harness), provider),
        do: {host, harness}
  end

  defp catalog_uses_provider?(module, provider),
    do: provider in Harness.credential_providers(module)

  defp background_info({:catalog_result, key, version, message}, state) do
    if Map.get(state.versions, key, 0) == version do
      background_info(message, state)
    else
      log_superseded_refresh_failure(message)
      {:noreply, state}
    end
  end

  defp background_info(:refresh_due, state), do: {:noreply, refresh_due(state)}

  defp background_info({:sign_in_renewal_asked, key, retry_at}, state),
    do: {:noreply, put_in(state, [:sign_in_renewal_retry_at, key], retry_at)}

  defp background_info(:resume_terminal_recoveries, state) do
    state =
      state.db
      |> TerminalCredentialFailure.resume_recoveries()
      |> Enum.reduce(state, &start_recovery(&2, &1))

    {:noreply, state}
  end

  defp background_info({:catalog_refresh, key, {:ok, entries}}, state) do
    background_info({:catalog_refresh, key, {:ok, entries, 0}}, state)
  end

  defp background_info({:catalog_refresh, key, {:ok, entries, omitted}}, state) do
    case terminal_incident(state, key) do
      %{id: incident_id} ->
        cache = terminal_cache(Map.get(state.entries, key, new_cache()), incident_id)
        {:noreply, put_in(state, [:entries, key], cache)}

      nil ->
        recheck? = match?(%{recheck: true}, state.entries[key])
        cache = successful_cache(entries, omitted, now_ms(state))
        state = put_in(state, [:entries, key], cache)
        {:noreply, maybe_recheck(state, key, recheck?)}
    end
  end

  defp background_info({:serving_catalog, key, account_id, result}, state) do
    cache = Map.get(state.entries, key, new_cache())

    cache =
      case {serving_added_account(state, key), result} do
        {%{"id" => ^account_id}, {:ok, entries, omitted}} ->
          successful_cache(entries, omitted, now_ms(state))
          |> Map.put(:added_account_id, account_id)

        {%{"id" => ^account_id}, {:ok, entries}} ->
          successful_cache(entries, 0, now_ms(state))
          |> Map.put(:added_account_id, account_id)

        _ ->
          Map.put(cache, :refreshing, false)
      end

    {:noreply, put_in(state, [:entries, key], cache)}
  end

  defp background_info(
         {:catalog_refresh, key, {:error, :subscription_catalog_unavailable}},
         state
       ) do
    recheck? = match?(%{recheck: true}, state.entries[key])

    cache = %{
      new_cache()
      | reason: :subscription_catalog_unavailable,
        attempted_at: now_ms(state)
    }

    state = put_in(state, [:entries, key], cache)
    {:noreply, maybe_recheck(state, key, recheck?)}
  end

  defp background_info({:catalog_refresh, {host, harness} = key, {:error, reason}}, state) do
    case terminal_provider(Harness.parse!(harness), reason) do
      {:ok, provider} when not is_nil(state.db) ->
        input = %{
          host: host,
          harness: harness,
          provider: provider,
          correlation_id: "catalog-attempt:" <> Id.uuid4(),
          source_kind: "catalog-final-401",
          principal: "process:tightbeam/model-catalog"
        }

        case persist_terminal_incident(state, input) do
          {:ok, {_status, incident}} ->
            Logger.warning(
              "model catalog #{harness} on #{host} terminal credential failure: incident=#{incident.id}"
            )

            cache =
              Map.get(state.entries, key, new_cache())
              |> terminal_cache(incident.id)

            {:noreply, put_in(state, [:entries, key], cache)}

          {:error, kind, cause} ->
            Logger.error(
              "model catalog #{harness} on #{host} terminal credential persistence failure: " <>
                ErrorDiagnostic.log_summary(kind, cause)
            )

            cache =
              Map.get(state.entries, key, new_cache())
              |> persistence_failure_cache()

            {:noreply, put_in(state, [:entries, key], cache)}
        end

      _ ->
        case state.entries[key] do
          nil ->
            unless optional_harness_absence?(harness, reason) do
              Logger.warning(
                "model catalog #{harness} on #{host} refresh failed with absent cache entry: " <>
                  ErrorDiagnostic.log_summary(:error, reason)
              )
            end

            {:noreply, state}

          cache ->
            retryable_failure? = retryable_catalog_failure?(reason)

            unless optional_harness_absence?(harness, reason) or
                     (retryable_failure? and cache.reason == reason) do
              Logger.warning(
                "model catalog #{harness} on #{host} refresh degraded: #{inspect(reason)}"
              )
            end

            recheck? = Map.get(cache, :recheck, false)
            attempted_at = if retryable_failure?, do: now_ms(state), else: cache.attempted_at

            cache =
              cache
              |> Map.put(:attempted_at, attempted_at)
              |> Map.put(:reason, reason)
              |> Map.put(:refreshing, false)
              |> Map.put(:recheck, false)

            state = put_in(state, [:entries, key], cache)
            {:noreply, maybe_recheck(state, key, recheck?)}
        end
    end
  end

  defp optional_harness_absence?(harness, {:needs_onboarding, :missing}),
    do: Harness.optional?(Harness.parse!(harness))

  # Its program is not on the host, so nobody has asked for it there.
  defp optional_harness_absence?(harness, {:executable_not_found, _program}),
    do: Harness.borrows_sign_ins?(Harness.parse!(harness))

  defp optional_harness_absence?(_harness, _reason), do: false

  defp background_info({:catalog_recovery, key, incident_id, fact_id, result}, state) do
    {outcome, entries, omitted} = recovery_outcome(result)

    resolution =
      TerminalCredentialFailure.finish_recovery(state.db, incident_id, fact_id, outcome)

    state =
      case {resolution, entries} do
        {{:resolved, _incident}, [_ | _]} ->
          {host, harness} = key

          Logger.info(
            "model catalog #{harness} on #{host} terminal credential failure resolved: " <>
              "incident=#{incident_id}"
          )

          put_in(state, [:entries, key], successful_cache(entries, omitted, now_ms(state)))

        {{:open, incident, successor}, _} ->
          state =
            update_in(state, [:entries, key], fn cache ->
              if is_map_key(cache || %{}, :added_account_id) do
                cache
              else
                terminal_cache(cache || new_cache(), incident.id)
              end
            end)

          if successor, do: start_recovery(state, successor), else: state

        {:stale, _} ->
          state
      end

    {:noreply, state}
  end

  # Hosts are re-read every pass rather than captured at init: `assimilate`
  # writes the registry while the gateway runs, and a satellite registered at
  # 10am must not need a restart to acquire a catalog. A bare mix task has no
  # DB owner to read the registry from (and must not create one), so it hands
  # in its own hosts source via the `:hosts` option instead.
  defp refresh_due(state) do
    hosts = enumerate_hosts(state)

    state =
      Enum.reduce(hosts, state, fn {host, host_config}, acc ->
        Enum.reduce(harness_names(), acc, fn harness, acc ->
          refresh_key(acc, {host, harness}, host_config)
        end)
      end)

    state |> renew_separate_accounts(hosts) |> drop_unconfigured(hosts)
  end

  defp enumerate_hosts(%{hosts: fun}) when is_function(fun, 0), do: fun.()
  defp enumerate_hosts(state), do: Placement.hosts(state.base_dir, state.db)

  # `force?` re-derives regardless of freshness (a credential-present arrived);
  # it is gated at the derivation, not by mutating `derived_at`, so an entry
  # that still holds fresh models keeps serving them (and `health/3` never reads
  # a nil `derived_at`) while the fresh derive runs.
  defp refresh_key(state, key, host_config, force? \\ false) do
    now = now_ms(state)
    cache = Map.get(state.entries, key) || new_cache()
    state = put_in(state, [:entries, key], cache)

    cond do
      cache.reason == :credential_transition_pending and not force? ->
        state

      cache.reason == :terminal_credential_persistence_failed ->
        put_in(state, [:entries, key], persistence_failure_cache(cache))

      true ->
        case terminal_incident(state, key) do
          nil ->
            refresh_unsuppressed(state, key, host_config, force?, now, cache)

          incident ->
            reconcile_initial_account(state, key, :unavailable)

            state
            |> refresh_serving_catalog(key, host_config, incident, cache, now)
            |> renew_rejected_sign_in(key, host_config)
        end
    end
  end

  defp terminal_incident(%{terminal_incidents: incidents}, key) when is_map(incidents),
    do: Map.get(incidents, key)

  defp terminal_incident(%{db: db}, {host, harness}) when not is_nil(db),
    do: TerminalCredentialFailure.get_open(db, host, harness)

  defp terminal_incident(_state, _key), do: nil

  defp persistence_failure_cache(cache) do
    cache
    |> Map.put(:entries, [])
    |> Map.put(:reason, :terminal_credential_persistence_failed)
    |> Map.put(:refreshing, false)
    |> Map.put(:recheck, false)
  end

  defp terminal_cache(cache, incident_id) do
    cache
    |> Map.delete(:added_account_id)
    |> Map.put(:entries, [])
    |> Map.put(:reason, {:terminal_credential_failure, incident_id})
    |> Map.put(:refreshing, false)
    |> Map.put(:recheck, false)
  end

  defp refresh_serving_catalog(state, key, host_config, incident, cache, now) do
    case serving_added_account(state, key) do
      nil ->
        put_in(state, [:entries, key], terminal_cache(cache, incident.id))

      %{"id" => id} = account ->
        cache =
          if Map.get(cache, :added_account_id) in [nil, id],
            do: cache,
            else: terminal_cache(cache, incident.id)

        state = put_in(state, [:entries, key], cache)

        if not cache.refreshing and expired?(cache, now, state.ttl_ms) do
          owner = state.owner
          version = Map.get(state.versions, key, 0)
          {host, harness} = key
          probe = probe_state(state, key, host_config)

          {:ok, _pid} =
            Task.start(fn ->
              result = derive_added_account(Harness.parse!(harness), probe, host, account)
              send(owner, {:catalog_result, key, version, {:serving_catalog, key, id, result}})
            end)

          put_in(state, [:entries, key], %{cache | refreshing: true, attempted_at: now})
        else
          state
        end
    end
  end

  defp refresh_unsuppressed(state, key, host_config, force?, now, cache) do
    if not cache.refreshing and (force? or expired?(cache, now, state.ttl_ms)) do
      owner = state.owner
      {renew?, state} = take_sign_in_renewal(state, key)
      probe = Map.put(probe_state(state, key, host_config), :renew_sign_in?, renew?)
      snapshot = state

      {:ok, _pid} =
        Task.start(fn ->
          send(
            owner,
            {:catalog_result, key, Map.get(snapshot.versions, key, 0),
             {:catalog_refresh, key, safely_derive(key, probe, snapshot)}}
          )
        end)

      state
      |> put_in([:entries, key, :refreshing], true)
      |> put_in([:entries, key, :attempted_at], now)
    else
      state
    end
  end

  # Proactive sign-in renewal (`TIGHTBEAM_SIGN_IN_RENEWAL`). Whether this pass
  # may ask the adapter about the sign-in in `slot`. Once the adapter has been
  # asked, the next hour is reserved (`sign_in_renewal_asked`), so a renewal
  # that keeps failing is asked for hourly rather than on every pass.
  defp take_sign_in_renewal(state, key, slot \\ "shared")

  defp take_sign_in_renewal(%{sign_in_renewal_enabled?: true} = state, {host, harness}, slot) do
    now = wall_ms()
    {Map.get(state.sign_in_renewal_retry_at, {host, harness, slot}, now) <= now, state}
  end

  defp take_sign_in_renewal(state, _key, _slot), do: {false, state}

  defp reserve_sign_in_renewal(state, {host, harness}, slot) do
    put_in(
      state,
      [:sign_in_renewal_retry_at, {host, harness, slot}],
      wall_ms() + @sign_in_renewal_retry_ms
    )
  end

  # Ask the harness adapter to renew `sign_in` when the adapter says it is due;
  # for the shared login, before the model list reads it. A renewed sign-in
  # works, so its rejected marks are cleared. What the renewal did otherwise
  # only shapes the log line: the model-list check that follows judges the
  # shared login as it always has.
  defp renew_sign_in(state, module, probe, sign_in, kind) do
    %{"host" => host, "harness" => harness, "slot" => slot} = sign_in

    send(
      state.owner,
      {:sign_in_renewal_asked, {host, harness, slot}, wall_ms() + @sign_in_renewal_retry_ms}
    )

    context = Map.merge(probe, %{credential_kind: kind, sign_in: sign_in})
    name = if slot == "shared", do: harness, else: "#{harness} account #{slot}"

    case SignInRenewal.renew_if_due(module, context, wall_ms()) do
      :renewed ->
        Logger.info("sign-in for #{name} on #{host} renewed before it expired")
        state.on_sign_in_renewed.(state, sign_in, module)

      {:not_renewed, result} ->
        Logger.warning(
          "sign-in renewal for #{name} on #{host} did not renew it: " <>
            SignInRenewal.not_renewed_reason(result)
        )

      {:no_renewal, reason} ->
        Logger.info("sign-in renewal for #{name} on #{host}: nothing to renew: #{reason}")

      {:not_due, remaining} ->
        Logger.debug(
          "sign-in renewal for #{name} on #{host}: next due in #{div(remaining, 60_000)} minutes"
        )
    end

    :ok
  end

  defp renew_shared_sign_in(state, module, probe, host) do
    case catalog_credential_kind(module, probe, state, host) do
      kind when kind in [:subscription, :api_key] ->
        renew_sign_in(state, module, probe, shared_sign_in(state, host, module), kind)

      _ ->
        :ok
    end
  end

  # A {host, harness} under a terminal credential incident gets no catalog
  # checks, so nothing else would notice that its sign-in works again. Asking
  # the harness to renew it is the check.
  defp renew_rejected_sign_in(state, {host, harness} = key, host_config) do
    case take_sign_in_renewal(state, key) do
      {true, state} ->
        # Catalog reads re-run this pass often; reserve now so only one ask runs.
        state = reserve_sign_in_renewal(state, key, "shared")
        probe = probe_state(state, key, host_config)
        snapshot = state

        {:ok, _pid} =
          Task.start(fn ->
            renew_shared_sign_in(snapshot, Harness.parse!(harness), probe, host)
          end)

        state

      {false, state} ->
        state
    end
  end

  # The accounts signed in beside the shared login. No model-list check reads
  # them, so each is asked about in its own task.
  defp renew_separate_accounts(%{sign_in_renewal_enabled?: true} = state, hosts) do
    for %{"host" => host, "harness" => harness, "slot" => "acct_" <> _ = slot} = account <-
          separate_accounts(state),
        account["loginState"] != "removed",
        host_config = hosts[host],
        module = Harness.enabled_module(harness),
        reduce: state do
      state ->
        key = {host, harness}

        case take_sign_in_renewal(state, key, slot) do
          {true, state} ->
            state = reserve_sign_in_renewal(state, key, slot)
            probe = probe_state(state, key, host_config)
            kind = if account["kind"] == "api_key", do: :api_key, else: :subscription
            snapshot = state

            {:ok, _pid} =
              Task.start(fn -> renew_sign_in(snapshot, module, probe, account, kind) end)

            state

          {false, state} ->
            state
        end
    end
  end

  defp renew_separate_accounts(state, _hosts), do: state

  defp separate_accounts(state),
    do: if(provider_accounts?(state), do: ProviderAccountRows.list(state.db), else: [])

  # The shared login's account row as it stands before the renewal is asked, so
  # its mark is cleared only for the sign-in that was renewed. Without provider
  # accounts it has no row.
  defp shared_sign_in(state, host, module) do
    harness = module.wire_name()

    (provider_accounts?(state) &&
       ProviderAccountRows.for_slot(state.db, host, harness, "shared")) ||
      %{"host" => host, "harness" => harness, "slot" => "shared"}
  end

  defp provider_accounts?(%{db: db, options: options}) do
    db != nil and
      match?(%{provider_accounts_enabled: true}, Map.get(options, :account_writer_config))
  end

  defp default_sign_in_renewed(%{db: nil}, _sign_in, _module), do: :ok

  defp default_sign_in_renewed(%{db: db}, sign_in, module) do
    :ok = SignInRenewal.sign_in_works(db, sign_in, module)
    Tightbeam.HarnessHealth.RecoverySchedule.sign_in_renewed(db, sign_in)
  end

  defp wall_ms, do: System.system_time(:millisecond)

  defp start_recovery(
         state,
         %{host: host, harness: harness, incident_id: incident_id, fact_id: fact_id} = claim
       ) do
    key = {host, harness}

    case Map.get(enumerate_hosts(state), host) do
      nil ->
        state

      host_config ->
        owner = state.owner
        # The incident is the shared login's, so only its own answer may end it.
        probe = state |> probe_state(key, host_config) |> Map.put(:shared_login_only?, true)
        snapshot = state

        {:ok, _pid} =
          Task.start(fn ->
            send(
              owner,
              {:catalog_result, key, Map.get(snapshot.versions, key, 0),
               {:catalog_recovery, key, incident_id, fact_id, safely_derive(key, probe, snapshot)}}
            )
          end)

        update_in(state, [:entries, key], fn cache ->
          if is_map_key(cache || %{}, :added_account_id) do
            cache
          else
            (cache || new_cache())
            |> Map.put(:reason, {:terminal_credential_failure, claim.incident_id})
            |> Map.put(:refreshing, true)
            |> Map.put(:recheck, false)
          end
        end)
    end
  end

  # A credential-present recognition re-derives one {host, harness} now,
  # forced (freshness is irrelevant — the world just changed). If a derive is
  # already in flight it may have read PRE-commit world-state (the credential
  # had not landed when it started), so rather than race a second task past it,
  # the entry is flagged to re-check when that derive completes — honored on
  # BOTH the success and error completion paths (`maybe_recheck`), because the
  # wired edge has no periodic sweep to fall back on and must not drop the
  # re-recognition on either outcome.
  defp force_rederive(state, {host, _harness} = key) do
    case Map.get(enumerate_hosts(state), host) do
      nil ->
        state

      host_config ->
        case state.entries[key] do
          %{refreshing: true} = cache ->
            put_in(state, [:entries, key], Map.put(cache, :recheck, true))

          _ ->
            refresh_key(state, key, host_config, true)
        end
    end
  end

  defp maybe_recheck(state, _key, false), do: state

  defp maybe_recheck(state, {host, _harness} = key, true) do
    case Map.get(enumerate_hosts(state), host) do
      nil -> state
      host_config -> refresh_key(state, key, host_config, true)
    end
  end

  defp drop_unconfigured(state, hosts) do
    entries =
      Map.filter(state.entries, fn {{host, _harness}, _cache} -> Map.has_key?(hosts, host) end)

    %{state | entries: entries}
  end

  defp new_cache do
    %{entries: [], derived_at: nil, attempted_at: nil, reason: :not_derived, refreshing: false}
  end

  defp successful_cache(entries, omitted, now) do
    %{
      entries: entries,
      omitted: omitted,
      derived_at: now,
      attempted_at: now,
      reason: nil,
      refreshing: false,
      recheck: false
    }
  end

  # What the probe sees is the OWNING host: its base_dir (where its credential
  # and its harness home live) and its ssh destination, which is what decides
  # local read versus remote probe inside the harness module.
  defp probe_state(state, {host, _harness}, host_config) do
    %{
      base_dir: host_config.base_dir,
      host_name: host,
      host_config: host_config,
      accounts: account_config(state),
      options: state.options
    }
  end

  defp safely_derive({host, harness}, probe, state) do
    try do
      module = Harness.parse!(harness)

      catalog_state =
        probe
        |> Map.put(:host_name, host)
        |> Map.put(:options, state.options)
        |> Map.put(:credential_status, fn provider, machine ->
          credential_status(state, provider, machine)
        end)

      # Renewal is asked before the onboarding check: a sign-in recorded as
      # rejected fails that check, and renewing it is how it is seen working.
      if Map.get(probe, :renew_sign_in?, false),
        do: renew_shared_sign_in(state, module, probe, host)

      result = derive_shared(module, catalog_state, probe, state, host)

      if provider_accounts?(state) and not Map.has_key?(probe, :shared_login_only?) do
        readiness =
          Harness.shared_login_readiness(module, &credential_status(state, &1, host), result)

        reconcile_initial_account(state, {host, harness}, readiness)
      end

      case result do
        {:error, {:needs_onboarding, _reason}} when not is_map_key(probe, :shared_login_only?) ->
          derive_added_account(module, probe, host, added_account(state, host, harness)) ||
            result

        _ ->
          result
      end
    rescue
      # Keep the old health classification for existing callers and attach the
      # safe typed node so callers can inspect the same exception and stack.
      error ->
        diagnostic =
          ErrorDiagnostic.exception(error, __STACKTRACE__,
            operation: "derive_catalog",
            phase: "catalog_derivation",
            origin: "model_catalog",
            host: host,
            harness: harness
          )

        Logger.warning("model catalog derivation raised: #{JSON.encode!(diagnostic)}")

        classification =
          {:exception, error.__struct__, ErrorDiagnostic.redact_text(Exception.message(error))}

        {:error, ErrorDiagnostic.diagnosed(classification, diagnostic)}
    catch
      kind, reason ->
        diagnostic =
          ErrorDiagnostic.caught(kind, reason, __STACKTRACE__,
            operation: "derive_catalog",
            phase: "catalog_derivation",
            origin: "model_catalog",
            host: host,
            harness: harness
          )

        Logger.warning("model catalog derivation caught: #{JSON.encode!(diagnostic)}")

        classification = {kind, redact_caught_reason(reason)}
        {:error, ErrorDiagnostic.diagnosed(classification, diagnostic)}
    end
  end

  defp reconcile_initial_account(state, {host, harness}, readiness) do
    if readiness && provider_accounts?(state) do
      Tightbeam.AccountServing.reconcile_initial_account(state.db, harness, host, readiness)
    end
  end

  defp derive_shared(module, catalog_state, probe, state, host) do
    with :onboarded <- catalog_onboarding_status(module, catalog_state, state, host),
         kind when kind in [:api_key, :subscription] <-
           catalog_credential_kind(module, catalog_state, state, host) do
      module.fetch_catalog(Map.put(probe, :credential_kind, kind))
    else
      {:needs_onboarding, reason} ->
        {:error, {:needs_onboarding, reason}}

      {:unavailable, detail} ->
        {:error, {:credential_status_unavailable, detail}}

      {:pending, nil} ->
        {:error, :credential_status_pending}

      # Onboarded, but the harness-home metadata records no kind. Refused rather than
      # defaulted: the two kinds read different routes, so a catalog derived
      # against a guessed kind would be a confident answer about the wrong
      # account. Production cannot reach this — `:onboarded` and a readable
      # kind have the same preconditions — but a half-migrated or
      # hand-assembled home can, and it deserves a refusal, not a guess.
      :none ->
        {:error, {:needs_onboarding, :missing}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # A host can hold no usable shared login and still be signed in through an
  # added account, whose sessions need a model list too. `nil` when there is no
  # such account or it gave no list, so the shared login's answer stands.
  defp derive_added_account(_module, _probe, _host, nil), do: nil

  defp derive_added_account(module, probe, host, account) do
    kind = if account["kind"] == "api_key", do: :api_key, else: :subscription

    case module.fetch_catalog(Map.merge(probe, %{credential_kind: kind, sign_in: account})) do
      {:error, reason} when reason != :subscription_catalog_unavailable ->
        Logger.warning(
          "model catalog #{module.wire_name()} on #{host} could not be read from account " <>
            "#{account["id"]}: " <> ErrorDiagnostic.log_summary(:error, reason)
        )

        nil

      result ->
        result
    end
  end

  defp serving_added_account(state, {host, harness}) do
    if provider_accounts?(state) do
      case Tightbeam.SessionAccountPins.route(state.db, nil, harness, host) do
        %{account_id: id, account_slot: "acct_" <> _} -> ProviderAccountRows.get(state.db, id)
        _ -> nil
      end
    end
  end

  # The account serving the harness, else the first one signed in.
  defp added_account(state, host, harness) do
    accounts =
      for %{"host" => ^host, "harness" => ^harness, "slot" => "acct_" <> _} = account <-
            separate_accounts(state),
          account["loginState"] == "signed_in" and account["enabled"],
          do: account

    serving = accounts != [] && ProviderAccounts.serving(state.db, harness, host)
    Enum.find(accounts, List.first(accounts), &(serving && &1["id"] == serving["accountId"]))
  end

  defp redact_caught_reason(reason) when is_binary(reason),
    do: ErrorDiagnostic.redact_text(reason)

  defp redact_caught_reason(reason) do
    rendered = inspect(reason)
    redacted = ErrorDiagnostic.redact_text(rendered)
    if redacted == rendered, do: reason, else: redacted
  end

  defp catalog_onboarding_status(Tightbeam.Harness.Antigravity, target, _state, _host) do
    if Tightbeam.Harness.Antigravity.credential_ready?(target, nil),
      do: :onboarded,
      else: {:needs_onboarding, :native_antigravity_profile_unavailable}
  end

  # A harness that serves several providers is onboarded once one of them is.
  defp catalog_onboarding_status(module, _catalog_state, state, host) do
    statuses =
      module
      |> Harness.credential_providers()
      |> Enum.map(&provider_onboarding_status(module, state, &1, host))

    case statuses do
      [status] ->
        status

      _ ->
        find = fn wanted -> Enum.find(statuses, wanted) end

        find.(&(&1 == {:needs_onboarding, :credential_server_unavailable})) ||
          find.(&(&1 == :onboarded)) ||
          find.(&match?({:unavailable, _}, &1)) ||
          find.(&(&1 == {:pending, nil})) ||
          {:needs_onboarding, :missing}
    end
  end

  # A borrowed sign-in counts only when it is a kind the borrower can use.
  defp provider_onboarding_status(module, state, provider, host) do
    if Harness.borrows_sign_ins?(module) and provider != named_provider(module) do
      case Credentials.borrowed_slot(account_config(state), host, provider) do
        "shared" ->
          status = credential_status(state, provider, host)
          kind = status == :onboarded && credential_kind(state, provider, host)

          if kind && kind != Harness.fixed_credential_kind(module),
            do: {:needs_onboarding, :missing},
            else: status

        nil ->
          {:needs_onboarding, :missing}

        _added ->
          :onboarded
      end
    else
      credential_status(state, provider, host)
    end
  end

  defp account_config(state),
    do: %{db: state.db, provider_accounts_enabled: provider_accounts?(state)}

  defp named_provider(module) do
    if function_exported?(module, :named_credential_provider, 0),
      do: module.named_credential_provider()
  end

  defp catalog_credential_kind(Tightbeam.Harness.Antigravity, _target, _state, _host),
    do: Tightbeam.Harness.Antigravity.native_account_kind()

  defp catalog_credential_kind(module, _catalog_state, state, host) do
    provider = module.credential_provider()

    cond do
      Harness.borrows_sign_ins?(module) ->
        Harness.fixed_credential_kind(module)

      # One of its other providers, which take API keys alone, is what is onboarded.
      length(Harness.credential_providers(module)) > 1 and
          credential_status(state, provider, host) != :onboarded ->
        :api_key

      true ->
        credential_kind(state, provider, host)
    end
  end

  defp credential_status(%{credential_status: status}, provider, _host)
       when is_function(status, 1),
       do: status.(provider)

  defp credential_status(%{credential_status: status}, provider, host)
       when is_function(status, 2),
       do: status.(provider, host)

  defp default_credential_status(provider, host) do
    server = Tightbeam.Credentials.server(host)

    case GenServer.whereis(server) do
      nil -> {:needs_onboarding, :credential_server_unavailable}
      _pid -> Tightbeam.Credentials.status(provider, server)
    end
  end

  defp credential_kind(%{credential_kind: kind}, _provider, _host)
       when is_atom(kind),
       do: kind

  defp credential_kind(%{credential_kind: kind}, provider, _host)
       when is_function(kind, 1),
       do: kind.(provider)

  defp credential_kind(%{credential_kind: kind}, provider, host)
       when is_function(kind, 2),
       do: kind.(provider, host)

  # `:subscription` when the lifecycle owner is unreachable, NOT `:none` — and
  # this is NOT #21's fail-open returning by another door. The credential GATE is
  # `credential_status/3`, checked one line above this in `safely_derive/3`, and
  # it already refuses `{:needs_onboarding, :credential_server_unavailable}` for
  # exactly this case; nothing derives a catalog past it. This value only decides
  # WHICH ROUTE an already-authorized derivation reads, and the pre-invariant
  # answer — the only kind that existed — is the right one when nobody can say
  # otherwise.
  defp default_credential_kind(provider, host) do
    server = Tightbeam.Credentials.server(host)

    case GenServer.whereis(server) do
      nil -> :subscription
      _pid -> Tightbeam.Credentials.kind(provider, server)
    end
  end

  defp health(%{entries: []} = cache, _now, _ttl),
    do: {:unavailable, cache.reason || :empty_inventory}

  defp health(%{reason: {:terminal_credential_failure, _} = reason}, _now, _ttl),
    do: {:unavailable, reason}

  defp health(cache, now, ttl) do
    freshness = if now - cache.derived_at < ttl, do: :fresh, else: :stale

    case cache do
      %{omitted: omitted} when omitted > 0 -> {:incomplete, freshness, omitted}
      _ -> freshness
    end
  end

  # Reads retry transient catalog and credential failures on a shorter interval
  # than the catalog TTL. A credential-present event bypasses it via a forced
  # refresh.
  defp expired?(cache, now, ttl) do
    cond do
      retryable_catalog_failure?(cache.reason) ->
        now - cache.attempted_at >= @credential_retry_ms

      cache.derived_at -> now - cache.derived_at >= ttl
      cache.attempted_at -> now - cache.attempted_at >= ttl
      true -> true
    end
  end

  @catalog_connection_error_codes ~w(
    ECONNABORTED
    ECONNREFUSED
    ECONNRESET
    EAI_AGAIN
    EHOSTUNREACH
    ENETUNREACH
    ENOTFOUND
    ETIMEDOUT
    UND_ERR_CONNECT_TIMEOUT
  )

  # curl exit 7 is a connection failure. Its captured stderr includes the
  # diagnostic; probes that leave stderr alone return just curl's 000 trailer.
  defp retryable_catalog_failure?({:probe_failed, 7, output}) when is_binary(output) do
    String.contains?(output, "curl: (7)") or output == "000" or
      String.ends_with?(output, "\n000")
  end

  # The remote Claude probe marks only ureq DNS and connection-establishment
  # failures; other request, credential-read, response-read, and HTTP errors differ.
  defp retryable_catalog_failure?({:probe_failed, 1, "catalog connection failed: " <> _}),
    do: true

  # Local Claude's :httpc connection stage has its own exact failure tag.
  defp retryable_catalog_failure?({:network, {:failed_connect, _detail}}), do: true

  # OpenCode's provider fetch and Cursor's CLI surface standard network errno
  # codes. HTTP statuses, malformed catalogs, and empty inventories do not match.
  defp retryable_catalog_failure?({:unreachable, detail}),
    do: catalog_connection_error?(detail)

  defp retryable_catalog_failure?({:cursor_catalog_probe_failed, exit, output})
       when is_integer(exit) and exit != 0 and is_binary(output),
       do: catalog_connection_error?(output)

  # Provider aggregates are retryable only when each reported failure is a
  # connection failure. Empty maps are absence sentinels, not failures.
  defp retryable_catalog_failure?({tag, errors})
       when tag in [:no_pi_catalog, :no_opencode_catalog] and is_map(errors) and
              map_size(errors) > 0,
       do: Enum.all?(Map.values(errors), &retryable_catalog_failure?/1)

  # OpenCode preserves an absent HTTP status for provider requests that failed
  # before receiving a response; match only a recognized connection code.
  defp retryable_catalog_failure?(%{"status" => nil, "message" => message})
       when is_binary(message),
       do: catalog_connection_error?(message)

  defp retryable_catalog_failure?({:local_openai_catalog_failed, _name, reason}),
    do: retryable_catalog_failure?(reason)

  defp retryable_catalog_failure?({tag, _provider, reason})
       when tag in [:pi_catalog_provider_failed, :catalog_provider_failed],
       do: retryable_catalog_failure?(reason)

  defp retryable_catalog_failure?({:needs_onboarding, _reason}), do: true
  defp retryable_catalog_failure?({:credential_status_unavailable, _detail}), do: true

  # `Tightbeam.Credentials.kind/2` timed out: its server is busy with a host
  # that is not answering.
  defp retryable_catalog_failure?(
         {:diagnosed,
          {:exit, {:timeout, {GenServer, :call, [_server, {:kind, _provider}, _timeout]}}},
          _diagnostic}
       ),
       do: true

  defp retryable_catalog_failure?(_reason), do: false

  defp catalog_connection_error?(detail) when is_binary(detail) do
    Enum.any?(@catalog_connection_error_codes, &String.contains?(detail, &1))
  end

  defp catalog_connection_error?(_detail), do: false

  defp now_ms(%{now: now}), do: now.()

  defp persist_terminal_incident(state, input) do
    try do
      {:ok, state.terminal_open.(state.db, input)}
    rescue
      error -> {:error, :error, error}
    catch
      kind, reason -> {:error, kind, reason}
    end
  end

  # A harness with several providers names the one that returned the sole failed
  # result; never infer it from onboarding precedence.
  defp terminal_provider(module, reason) do
    providers = Harness.credential_providers(module)

    case {final_401?(reason), providers, reason} do
      {false, _providers, _reason} ->
        :error

      {true, [_only], _reason} ->
        {:ok, module.credential_provider() |> Atom.to_string()}

      {true, _several, {tag, provider, _reason}}
      when tag in [:pi_catalog_provider_failed, :catalog_provider_failed] ->
        {:ok, to_string(provider)}

      _ ->
        :error
    end
  end

  defp final_401?({:http_status, 401, _body}), do: true
  defp final_401?({:local_openai_catalog_failed, _name, reason}), do: final_401?(reason)
  defp final_401?({:pi_catalog_provider_failed, _provider_key, reason}), do: final_401?(reason)
  defp final_401?({:catalog_provider_failed, _provider_key, reason}), do: final_401?(reason)

  defp final_401?(_reason), do: false

  defp recovery_outcome({:ok, [_ | _] = entries}), do: {"catalog_published", entries, 0}

  defp recovery_outcome({:ok, [_ | _] = entries, omitted}),
    do: {"catalog_published", entries, omitted}

  defp recovery_outcome({:ok, []}), do: {"empty_catalog", [], 0}

  defp recovery_outcome({:error, reason}) do
    {if(final_401?(reason), do: "final_401", else: "transient_failure"), [], 0}
  end

  defp safe_call(server, request) do
    try do
      {:ok, GenServer.call(server, request)}
    catch
      :exit, {:noproc, {GenServer, :call, _}} ->
        :unavailable

      :exit, reason ->
        summary = ErrorDiagnostic.log_summary(:exit, catalog_call_cause(reason))
        Logger.warning("model catalog request failed: #{summary}")
        :unavailable
    end
  end

  defp log_superseded_refresh_failure({:catalog_refresh, {host, harness}, {:error, reason}}) do
    unless reason == :subscription_catalog_unavailable or
             optional_harness_absence?(harness, reason) do
      Logger.warning(
        "model catalog #{harness} on #{host} superseded refresh failed: " <>
          ErrorDiagnostic.log_summary(:error, reason)
      )
    end
  end

  defp log_superseded_refresh_failure(_message), do: :ok

  defp catalog_call_cause({{%{__exception__: true} = error, stack}, {GenServer, :call, _}})
       when is_list(stack),
       do: error

  defp catalog_call_cause({reason, {GenServer, :call, _}}), do: reason
  defp catalog_call_cause(reason), do: reason

  defp harness_names, do: Enum.map(Harness.all(), & &1.wire_name())
end
