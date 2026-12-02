defmodule Tightbeam.D1Read do
  @moduledoc false

  alias Tightbeam.{DB, Identity, Keyset, StateResources}
  alias Tightbeam.DB.Txn

  @resources %{
    config: %{resource: "config", route: "config.collection", filters: ~w(key), order: ~w(key)},
    host_environment: %{
      resource: "host environment",
      route: "host_environment.collection",
      filters: ~w(host harness name),
      order: ~w(host harness name)
    },
    hosts: %{resource: "hosts", route: "hosts.collection", filters: ~w(host), order: ~w(host)},
    users: %{
      resource: "users",
      route: "users.collection",
      filters: ~w(userId),
      order: ~w(userId)
    },
    identity: %{
      resource: "identity",
      route: "identity.collection",
      filters: ~w(name state),
      order: ~w(name)
    },
    kungfu: %{
      resource: "kungfu",
      route: "kungfu.collection",
      filters: ~w(status rootArchetype),
      order: ~w(name)
    }
  }

  @doc "The sole maintenance-line D1 resource catalog."
  def spec(resource), do: Map.fetch!(@resources, resource)

  @doc "Maintenance-line D1 resources are visible to every authenticated principal."
  def visible?(resource, _is_admin)
      when resource in [:config, :host_environment, :hosts, :users, :identity, :kungfu],
      do: true

  def visible?(_resource, is_admin), do: is_admin

  @doc "Read a fixed-shape D1 collection from current 0.1.9 sources."

  def collection(db, base_dir, resource, filters) do
    resource
    |> rows(db, base_dir)
    |> Enum.filter(&matches?(&1, filters))
    |> Enum.sort_by(&tuple(resource, &1))
  end

  @doc "Fetch a bounded keyset page from a database-backed D1 collection."
  def page(db, base_dir, resource, filters, boundary, limit) do
    case resource do
      :config ->
        sql_page(
          db,
          "SELECT key, value, updatedAt FROM org_settings",
          "org_settings",
          filters,
          ["key"],
          boundary,
          limit,
          fn [key, _value, _updated_at] -> [key] end,
          &config_item/1,
          "key NOT GLOB 'record-event-feed-activation:*'"
        )

      :host_environment ->
        sql_page(
          db,
          "SELECT host, harness, name, valuePresent, updatedAt, rowVersion FROM host_environment_projection",
          "host_environment_projection",
          filters,
          ["host", "harness", "name"],
          boundary,
          limit,
          fn [host, harness, name | _] -> [host, harness, name] end,
          &host_environment_item/1
        )

      :hosts ->
        sql_page(
          db,
          "SELECT name FROM hosts",
          "hosts",
          Map.new(filters, fn
            {"host", values} -> {"name", values}
            pair -> pair
          end),
          ["name"],
          boundary,
          limit,
          fn [host] -> [host] end,
          fn [host] -> %{"host" => host, "rowVersion" => 1} end
        )

      :users ->
        sql_page(
          db,
          "SELECT userId, isAdmin, createdAt FROM users",
          "users",
          filters,
          ["userId"],
          boundary,
          limit,
          fn [user_id | _] -> [user_id] end,
          &user_item/1
        )

      :identity ->
        finite_page(collection(db, base_dir, resource, filters), resource, boundary, limit)

      :kungfu ->
        finite_page(collection(db, base_dir, resource, filters), resource, boundary, limit)
    end
  end

  def detail(db, _base_dir, :host_environment, {host, harness, name}) do
    case StateResources.query_host_environment(db, host, harness, name) do
      nil -> nil
      row -> StateResources.host_environment(row)
    end
  end

  def detail(db, base_dir, resource, id) do
    collection(db, base_dir, resource, %{})
    |> Enum.find(&(detail_id(resource, &1) == id))
  end

  def tuple(resource, item), do: Enum.map(spec(resource).order, &Map.fetch!(item, &1))

  @doc "Encode one public D1 item in its ruled field order without map-order drift."
  def encode(resource, item) do
    fields =
      case resource do
        :config ->
          ~w(key value updatedAt rowVersion)

        :host_environment ->
          ~w(host harness name value valuePresent updatedAt rowVersion)

        :hosts ->
          ~w(host rowVersion)

        :users ->
          ~w(userId isAdmin createdAt rowVersion)

        :identity ->
          ~w(name liveRevision state sessionRevisions staleness conflicts rowVersion)

        :kungfu ->
          ~w(name purpose phrases rootArchetype installedRevision status documents rowVersion)
      end

    "{" <>
      Enum.map_join(fields, ",", &(JSON.encode!(&1) <> ":" <> JSON.encode!(Map.fetch!(item, &1)))) <>
      "}"
  end

  defp rows(:config, db, _base_dir) do
    {:ok, rows} =
      DB.query(
        db,
        "SELECT key, value, updatedAt FROM org_settings " <>
          "WHERE key NOT GLOB 'record-event-feed-activation:*' ORDER BY key"
      )

    Enum.map(rows, fn [key, value, updated_at] ->
      %{
        "key" => key,
        "value" => if(key == "default-archetype", do: value, else: nil),
        "updatedAt" => updated_at,
        "rowVersion" => updated_at
      }
    end)
  end

  defp rows(:host_environment, db, _base_dir) do
    db
    |> StateResources.query_host_environment(%{})
    |> Enum.map(&StateResources.host_environment/1)
  end

  defp rows(:hosts, db, _base_dir) do
    {:ok, rows} = DB.query(db, "SELECT name FROM hosts ORDER BY name")
    Enum.map(rows, fn [host] -> %{"host" => host, "rowVersion" => 1} end)
  end

  defp rows(:users, db, _base_dir) do
    {:ok, rows} =
      DB.query(db, "SELECT userId, isAdmin, createdAt FROM users ORDER BY userId")

    Enum.map(rows, fn [user_id, is_admin, created_at] ->
      %{
        "userId" => user_id,
        "isAdmin" => is_admin == 1,
        "createdAt" => created_at,
        "rowVersion" => created_at
      }
    end)
  end

  defp rows(:identity, db, base_dir) do
    status = Identity.status(base_dir)

    {:ok, revisions} =
      DB.query(
        db,
        "SELECT sessionKey, identityRevision FROM sessions WHERE identityRevision IS NOT NULL ORDER BY sessionKey"
      )

    session_revisions = Map.new(revisions, fn [key, revision] -> {key, revision} end)
    live_revision = status.live_revision

    [
      %{
        "name" => "served",
        "liveRevision" => live_revision,
        "state" => Atom.to_string(status.state),
        "sessionRevisions" => session_revisions,
        "staleness" =>
          session_revisions
          |> Enum.flat_map(fn {key, revision} ->
            if revision == live_revision, do: [], else: [key]
          end)
          |> Enum.sort(),
        "conflicts" => Enum.sort(status.conflicting_paths),
        "rowVersion" => 1
      }
    ]
  end

  defp rows(:kungfu, _db, base_dir) do
    Identity.public_kungfu_names(base_dir)
    |> Enum.map(&Identity.public_kungfu(base_dir, &1))
  end

  defp sql_page(
         db,
         select_from,
         probe_from,
         filters,
         order,
         boundary,
         limit,
         tuple,
         mapper,
         base_where \\ nil
       ) do
    {filter_where, params} = in_filters(filters)
    where = join_where(base_where, filter_where)

    case DB.read_transaction(db, fn txn ->
           query = fn sql, query_params -> Txn.q(txn, sql, query_params) end

           page =
             Keyset.page(
               query,
               select_from,
               probe_from,
               where,
               params,
               order,
               boundary,
               limit,
               tuple
             )

           %{items: Enum.map(page.rows, mapper), flags: page}
         end) do
      {:ok, page} -> page
      {:error, error} -> DB.raise_read_error!(error)
    end
  end

  defp join_where(nil, where), do: where
  defp join_where(where, nil), do: where
  defp join_where(base, filter), do: "(" <> base <> ") AND (" <> filter <> ")"

  defp finite_page(rows, resource, boundary, limit) do
    tuple = &tuple(resource, &1)

    selected =
      case boundary do
        :latest -> Enum.take(rows, -limit)
        :earliest -> Enum.take(rows, limit)
        {:before, cursor} -> rows |> Enum.filter(&(tuple.(&1) < cursor)) |> Enum.take(-limit)
        {:after, cursor} -> rows |> Enum.filter(&(tuple.(&1) > cursor)) |> Enum.take(limit)
      end

    flags =
      case {boundary, selected} do
        {{:before, cursor}, []} ->
          %{has_more_before: false, has_more_after: Enum.any?(rows, &(tuple.(&1) > cursor))}

        {{:after, cursor}, []} ->
          %{has_more_before: Enum.any?(rows, &(tuple.(&1) < cursor)), has_more_after: false}

        {_boundary, []} ->
          %{has_more_before: false, has_more_after: false}

        {_boundary, page} ->
          first = tuple.(hd(page))
          last = tuple.(List.last(page))

          %{
            has_more_before: Enum.any?(rows, &(tuple.(&1) < first)),
            has_more_after: Enum.any?(rows, &(tuple.(&1) > last))
          }
      end

    %{items: selected, flags: flags}
  end

  defp in_filters(filters) do
    filters
    |> Enum.sort()
    |> Enum.reduce({[], []}, fn {field, values}, {clauses, params} ->
      placeholders = Enum.map_join(values, ", ", fn _ -> "?" end)
      {clauses ++ ["#{filter_column(field)} IN (#{placeholders})"], params ++ values}
    end)
    |> case do
      {[], _params} -> {nil, []}
      {clauses, params} -> {Enum.join(clauses, " AND "), params}
    end
  end

  defp filter_column("key"), do: "key"
  defp filter_column("host"), do: "host"
  defp filter_column("harness"), do: "harness"
  defp filter_column("name"), do: "name"
  defp filter_column("userId"), do: "userId"

  defp config_item([key, value, updated_at]) do
    %{
      "key" => key,
      "value" => if(key == "default-archetype", do: value, else: nil),
      "updatedAt" => updated_at,
      "rowVersion" => updated_at
    }
  end

  defp host_environment_item([host, harness, name, value_present, updated_at, row_version]) do
    %{
      "host" => host,
      "harness" => harness,
      "name" => name,
      "value" => nil,
      "valuePresent" => value_present == 1,
      "updatedAt" => updated_at,
      "rowVersion" => row_version
    }
  end

  defp user_item([user_id, is_admin, created_at]) do
    %{
      "userId" => user_id,
      "isAdmin" => is_admin == 1,
      "createdAt" => created_at,
      "rowVersion" => created_at
    }
  end

  defp matches?(item, filters) do
    Enum.all?(filters, fn {field, values} ->
      Map.get(item, field) in values
    end)
  end

  defp detail_id(:config, item), do: item["key"]
  defp detail_id(:hosts, item), do: item["host"]
  defp detail_id(:users, item), do: item["userId"]
  defp detail_id(:identity, item), do: item["name"]
  defp detail_id(:kungfu, item), do: item["name"]
end
