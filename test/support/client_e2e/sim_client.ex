defmodule Tightbeam.ClientE2E.SimClient do
  @moduledoc """
  The SIM CLIENT — a scripted Tightbeam Chat client that speaks the gateway's
  real wire: REST routes (`Tightbeam.Wire.Router`) over real HTTP and the
  Firehose change stream (`Tightbeam.Wire.ChangeSocket`, `/ws/changes`,
  protocol 2) over a real WebSocket. It is what Chat does: enroll a device,
  read the stream catalog and history over REST, send over REST, and build
  its live timeline from Firehose notices.

  It is a client, not a fixture. Nothing here reaches into the gateway's
  processes or database; every observation is a Firehose frame that arrived
  on the change stream or a JSON body that came back from a route. That
  constraint is what makes the journeys' CLIENT column meaningful — the frame
  log this module accumulates is the driver's analog of the app's
  accessibility tree, and an assertion over it is an assertion about what a
  client could show.

  ## The frame log and watermarks

  Every frame the change stream delivers is appended to `frames`, in arrival
  order, stamped with a `receivedAt` millisecond of the DRIVER's own clock —
  an observation about this client, not a reach into the gateway, and the
  only way an oracle can tell live delivery from an order-preserving flush of
  everything at the end. Notices are `%{"type" => "change", "class" => ...,
  "payload" => ..., "refs" => ...}`; `message/1`, `turn/1` and `notice/2`
  read them.

  The log is never consumed: oracles re-read history, and a turn's proof usually
  spans several frames (echo → turn started → reply → turn ended). `mark/1`
  returns a watermark into that log and `await/4` scans forward from one, so an
  assertion about THIS turn cannot be satisfied by a frame from the previous
  one — the failure mode that makes a green journey worthless.

  ## Auth shape

  `pair/3` enrolls a device over `POST /api/setup/device` and `seed_main/3`
  creates the device user's Main over `POST /api/setup/main-session`, the two
  routes `tightbeam setup` uses. `connect/4` opens the long-lived change
  stream with the device token and reads the stream catalog. The device token
  is the HTTP bearer for client routes. Sending a message is
  `POST /agent/dispatch` verb `post` with the org cliToken naming the device's
  user, which is the route Chat sends through; pass `cli_token:` to
  `connect/4` to enable `post/3`.
  """

  alias Tightbeam.ClientE2E.WS

  @type t :: %__MODULE__{
          host: String.t(),
          port: :inet.port_number(),
          ws: WS.t() | nil,
          token: String.t() | nil,
          cli_token: String.t() | nil,
          user_id: String.t() | nil,
          device_id: String.t() | nil,
          is_admin: boolean(),
          streams: [map()] | nil,
          frames: [map()],
          closed: boolean(),
          submitter: map() | nil,
          counter: non_neg_integer()
        }

  defstruct [
    :host,
    :port,
    :ws,
    :token,
    :cli_token,
    :user_id,
    :device_id,
    :streams,
    :submitter,
    is_admin: false,
    frames: [],
    closed: false,
    counter: 0
  ]

  @http_timeout_ms 30_000
  @subscription_id "client-e2e"

  @doc """
  Enrolls a device over `POST /api/setup/device`.

  Returns the device token and user id on success, or the gateway's own
  refusal code (`pair_pending` | `pair_denied` | another wire error code).
  """
  @spec pair(String.t(), :inet.port_number(), keyword()) ::
          {:ok, %{token: String.t(), user_id: String.t()}} | {:error, term()}
  def pair(host, port, opts) do
    body = %{
      "deviceId" => Keyword.fetch!(opts, :device_id),
      "claimedName" => Keyword.get(opts, :claimed_name, "sim-client"),
      "deviceInfo" => %{"platform" => "sim", "model" => "client-e2e"}
    }

    case http(host, port, nil, :post, "/api/setup/device", body) do
      {200, %{"token" => token, "userId" => user_id}} when is_binary(token) ->
        {:ok, %{token: token, user_id: user_id}}

      {_status, %{"error" => %{"code" => code}}} ->
        {:error, code}

      other ->
        {:error, {:unexpected_pair_response, other}}
    end
  end

  @doc """
  Creates the device user's Main over `POST /api/setup/main-session` and
  returns its session key.
  """
  @spec seed_main(String.t(), :inet.port_number(), String.t()) ::
          {:ok, String.t()} | {:error, term()}
  def seed_main(host, port, token) do
    case http(host, port, token, :post, "/api/setup/main-session", %{}) do
      {200, %{"sessionKey" => key}} when is_binary(key) -> {:ok, key}
      {_status, %{"error" => %{"code" => code}}} -> {:error, code}
      other -> {:error, {:unexpected_main_session_response, other}}
    end
  end

  @doc """
  Opens the device's Firehose change stream and reads the stream catalog.

  The change stream is authenticated with the device token and carries one
  unfiltered subscription, so every notice the device's user may see lands in
  the frame log. Returns once `subscription_ready` has arrived — the point
  from which nothing committed can be missed — and `GET /api/streams` has
  answered; the catalog is in `streams`.

  Options: `:device_id` (required), `:cli_token` (enables `post/3`),
  `:timeout`.
  """
  @spec connect(String.t(), :inet.port_number(), String.t(), keyword()) ::
          {:ok, t()} | {:error, term()}
  def connect(host, port, token, opts \\ []) do
    timeout_ms = Keyword.get(opts, :timeout, 15_000)

    case WS.connect(host, port, "/ws/changes?protocolVersion=2") do
      {:error, reason} ->
        {:error, reason}

      {:ok, ws} ->
        client = %__MODULE__{
          host: host,
          port: port,
          ws: ws,
          token: token,
          cli_token: Keyword.get(opts, :cli_token),
          device_id: Keyword.fetch!(opts, :device_id)
        }

        # A refused connect leaves a socket behind unless the failure path
        # closes it; only the SUCCESS path hands the socket to the caller.
        case open(client, timeout_ms) do
          {:ok, client} ->
            {:ok, client}

          {:error, reason, client} ->
            disconnect(client)
            {:error, reason}
        end
    end
  end

  defp open(client, timeout_ms) do
    subscribe = %{
      "type" => "subscribe",
      "subscriptionId" => @subscription_id,
      "protocolVersion" => 2,
      "filters" => %{}
    }

    with :ok <- send_frame(client, %{"type" => "auth", "token" => client.token}),
         :ok <- send_frame(client, subscribe),
         {:ok, client} <- authenticated(client, timeout_ms),
         {:ok, %{"type" => "subscription_ready"}, client} <-
           await(client, 0, &(&1["type"] in ["subscription_ready", "error"]), timeout_ms),
         {:ok, client} <- read_streams(client) do
      {:ok, client}
    else
      {:ok, %{"type" => "error"} = refused, client} ->
        {:error, {:subscribe_refused, refused}, client}

      {:error, reason} ->
        {:error, reason, client}

      {:error, reason, client} ->
        {:error, reason, client}
    end
  end

  # The change stream answers the auth frame before it handles the subscribe
  # frame that follows it, but it admits an unrecognized token as an
  # unauthenticated observer instead of refusing it: then the subscription
  # becomes ready with no auth_result before it, and that is the refusal.
  defp authenticated(client, timeout_ms) do
    case await(
           client,
           0,
           &(&1["type"] in ["auth_result", "subscription_ready", "error"]),
           timeout_ms
         ) do
      {:ok, %{"type" => "auth_result", "success" => true} = result, client} ->
        {:ok, %{client | user_id: result["userId"], is_admin: result["isAdmin"] == true}}

      {:ok, %{"type" => "auth_result", "reason" => reason}, client} ->
        {:error, reason, client}

      {:ok, _other, client} ->
        {:error, "auth_failed", client}

      {:error, reason, client} ->
        {:error, reason, client}
    end
  end

  defp read_streams(client) do
    case get(client, "/api/streams") do
      {200, %{"streams" => streams}} when is_list(streams) -> {:ok, %{client | streams: streams}}
      {_status, %{"error" => %{"code" => code}}} -> {:error, code, client}
      other -> {:error, {:unexpected_streams_response, other}, client}
    end
  end

  @doc """
  Closes the client's change stream and connects again with the same device
  identity, token and send credential: the app reconnecting by itself. The
  new client's frame log starts empty.
  """
  @spec reconnect(t(), keyword()) :: {:ok, t()} | {:error, term()}
  def reconnect(%__MODULE__{} = client, opts \\ []) do
    _ = disconnect(client)

    connect(client.host, client.port, client.token,
      device_id: client.device_id,
      cli_token: client.cli_token,
      timeout: Keyword.get(opts, :timeout, 30_000)
    )
  end

  @doc """
  Opens a second Firehose change stream with the client's token and one
  subscription with `filters`.

  Returns a separate client whose frame log holds that stream's frames; read
  it with `await/4`, `settle/2` and `frames/1`, and close it with
  `disconnect/1`.
  """
  @spec changes(t(), map(), keyword()) :: {:ok, t()} | {:error, term()}
  def changes(%__MODULE__{} = client, filters, opts \\ []) do
    timeout_ms = Keyword.get(opts, :timeout, 15_000)

    case WS.connect(client.host, client.port, "/ws/changes?protocolVersion=2") do
      {:error, reason} ->
        {:error, reason}

      {:ok, ws} ->
        stream = %__MODULE__{
          host: client.host,
          port: client.port,
          ws: ws,
          token: client.token,
          device_id: client.device_id
        }

        subscribe = %{
          "type" => "subscribe",
          "subscriptionId" => @subscription_id,
          "protocolVersion" => 2,
          "filters" => filters
        }

        with :ok <- send_frame(stream, %{"type" => "auth", "token" => client.token}),
             {:ok, %{"success" => true}, stream} <-
               await(stream, 0, &(&1["type"] == "auth_result"), timeout_ms),
             :ok <- send_frame(stream, subscribe) do
          {:ok, stream}
        else
          {:ok, refused, stream} ->
            disconnect(stream)
            {:error, {:changes_auth_refused, refused}}

          {:error, reason, stream} ->
            disconnect(stream)
            {:error, reason}

          {:error, reason} ->
            disconnect(stream)
            {:error, reason}
        end
    end
  end

  defp send_frame(%__MODULE__{ws: ws}, frame), do: WS.send_text(ws, JSON.encode!(frame))

  @doc "Closes the change stream. Safe to call on an already-closed client."
  @spec disconnect(t()) :: t()
  def disconnect(%__MODULE__{ws: nil} = client), do: client

  def disconnect(%__MODULE__{ws: ws} = client) do
    WS.close(ws)
    %{client | ws: nil, closed: true}
  end

  @doc """
  Loses the change stream without closing it (see `WS.drop/1`): the app's
  network going away. Safe to call on an already-closed client.
  """
  @spec drop(t()) :: t()
  def drop(%__MODULE__{ws: nil} = client), do: client

  def drop(%__MODULE__{ws: ws} = client) do
    WS.drop(ws)
    %{client | ws: nil, closed: true}
  end

  @doc """
  Sends a message over REST and returns the generated clientMessageId.

  The id shape is the wire contract (`c_` prefix or `invalid_message`), and it
  is the correlation key for every turn oracle: the echo notice carries it as
  `clientMessageId` and the assistant reply as `replyToClientMessageId`. The
  turn that answers it names the echo's server id as its `messageId`.
  """
  @spec post(t(), String.t(), String.t(), [map()]) ::
          {:ok, t(), String.t()} | {:error, term()}
  def post(client, session_key, content, attachments \\ [])

  def post(%__MODULE__{cli_token: nil}, _session_key, _content, _attachments),
    do: {:error, :no_cli_token}

  def post(client, session_key, content, attachments) do
    client = %{client | counter: client.counter + 1}
    id = "c_sim_#{System.unique_integer([:positive, :monotonic])}_#{client.counter}"

    body = %{
      "verb" => "post",
      "sessionKey" => session_key,
      "asUser" => client.user_id,
      "params" =>
        Map.merge(
          %{
            "clientMessageId" => id,
            "deviceId" => client.device_id,
            "content" => content,
            "attachments" => attachments
          },
          if(client.submitter, do: %{"submitter" => client.submitter}, else: %{})
        )
    }

    case post_json_as(client, client.cli_token, "/agent/dispatch", body) do
      {200, _result} -> {:ok, client, id}
      other -> {:error, other}
    end
  end

  @doc """
  Sets the display name Chat keeps on this device and sends with each post as
  `submitter`; nil sends none.
  """
  @spec named(t(), String.t() | nil) :: t()
  def named(client, nil), do: %{client | submitter: nil}

  def named(client, name),
    do: %{client | submitter: %{"identity" => client.user_id, "displayName" => name}}

  @doc "Uploads a file with the device bearer; returns the attachment `post/4` takes."
  @spec upload(t(), String.t(), String.t(), binary()) :: {:ok, map()} | {:error, term()}
  def upload(client, filename, mime_type, bytes) do
    boundary = "sim#{System.unique_integer([:positive])}"

    body = """
    --#{boundary}\r
    content-disposition: form-data; name="file"; filename="#{filename}"\r
    content-type: #{mime_type}\r
    \r
    #{bytes}\r
    --#{boundary}--\r
    """

    type = "multipart/form-data; boundary=#{boundary}"

    case http(client.host, client.port, client.token, :post, "/upload", {type, body}) do
      {200, %{"assetId" => _, "mimeType" => _, "size" => _} = asset} ->
        {:ok, asset |> Map.take(~w(assetId mimeType size)) |> Map.put("filename", filename)}

      other ->
        {:error, other}
    end
  end

  @doc "Downloads an uploaded file with the device bearer; returns its type and exact bytes."
  @spec download(t(), String.t()) :: {:ok, String.t(), binary()} | {:error, term()}
  def download(client, asset_id) do
    path = "/download/" <> URI.encode(asset_id, &URI.char_unreserved?/1)

    case http_raw(client.host, client.port, client.token, :get, path, nil) do
      {200, headers, bytes} ->
        {_, type} = List.keyfind(headers, ~c"content-type", 0, {nil, ~c""})
        {:ok, to_string(type), bytes}

      {status, _headers, body} ->
        {:error, {status, body}}
    end
  end

  @doc """
  The session's whole transcript over `GET /api/sessions/:key/messages`, in
  seq order: what Chat reads to rebuild a timeline after reconnecting.
  """
  @spec history(t(), String.t()) :: {:ok, [map()]} | {:error, term()}
  def history(client, session_key) do
    with {:ok, pages} <- history_pages(client, session_key) do
      {:ok,
       pages
       |> List.flatten()
       |> Enum.uniq_by(& &1["id"])
       |> Enum.sort_by(& &1["seq"])}
    end
  end

  @doc """
  The same walk as `history/2`, returning each response's items as the gateway
  sent them, one list per response, with nothing merged or removed.
  """
  @spec history_pages(t(), String.t()) :: {:ok, [[map()]]} | {:error, term()}
  def history_pages(client, session_key) do
    path = "/api/sessions/#{URI.encode(session_key, &URI.char_unreserved?/1)}/messages"

    with {:ok, items, page} <- history_page(client, path, []),
         {:ok, older} <-
           history_walk(client, path, page, "before", "oldestCursor", "hasMoreBefore"),
         {:ok, newer} <- history_walk(client, path, page, "after", "newestCursor", "hasMoreAfter") do
      {:ok, older ++ [items] ++ newer}
    end
  end

  defp history_page(client, path, query) do
    case get(client, path, query) do
      {200, %{"items" => items, "page" => page}} when is_list(items) -> {:ok, items, page}
      other -> {:error, {:history, other}}
    end
  end

  defp history_walk(client, path, page, direction, cursor_key, more_key) do
    if page[more_key] == true and is_binary(page[cursor_key]) do
      with {:ok, items, next} <- history_page(client, path, [{direction, page[cursor_key]}]),
           {:ok, rest} <- history_walk(client, path, next, direction, cursor_key, more_key) do
        {:ok, [items | rest]}
      end
    else
      {:ok, []}
    end
  end

  # --- reading notices -------------------------------------------------------

  @doc "The notice's payload when `frame` is a change notice of `class`, else nil."
  @spec notice(map(), String.t()) :: map() | nil
  def notice(%{"type" => "change", "class" => class, "payload" => payload}, class)
      when is_map(payload),
      do: payload

  def notice(_frame, _class), do: nil

  @doc "The message when `frame` is a `message.created` notice, else nil."
  @spec message(map()) :: map() | nil
  def message(frame), do: notice(frame, "message.created")

  @doc """
  The turn when `frame` is a `turn.queued`, `turn.started` or `turn.ended`
  notice, with the notice's class added as `"class"`; else nil.
  """
  @spec turn(map()) :: map() | nil
  def turn(%{"type" => "change", "class" => "turn." <> _ = class, "payload" => payload})
      when is_map(payload),
      do: Map.put(payload, "class", class)

  def turn(_frame), do: nil

  # --- the frame log ---------------------------------------------------------

  @doc "A watermark into the frame log; pass it to `await/4` to scope a wait to what follows."
  @spec mark(t()) :: non_neg_integer()
  def mark(%__MODULE__{frames: frames}), do: length(frames)

  @doc "All frames received so far, in arrival order."
  @spec frames(t()) :: [map()]
  def frames(%__MODULE__{frames: frames}), do: frames

  @doc "Frames received at or after `watermark`, in arrival order."
  @spec frames_since(t(), non_neg_integer()) :: [map()]
  def frames_since(%__MODULE__{frames: frames}, watermark), do: Enum.drop(frames, watermark)

  @doc "The first frame at or after `watermark` matching `predicate`, or nil. Reads nothing."
  @spec find(t(), non_neg_integer(), (map() -> boolean())) :: map() | nil
  def find(client, watermark, predicate) do
    client |> frames_since(watermark) |> Enum.find(predicate)
  end

  @doc """
  Waits for a frame at or after `watermark` matching `predicate`, reading from
  the change stream as needed. Frames read along the way stay in the log.
  """
  @spec await(t(), non_neg_integer(), (map() -> boolean()), timeout()) ::
          {:ok, map(), t()} | {:error, :timeout | :closed | term(), t()}
  def await(client, watermark, predicate, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    await_until(client, watermark, predicate, deadline)
  end

  @doc """
  Reads frames for `duration_ms` without waiting for anything in particular.

  This is the shape of a negative assertion: "the turn ends and no new one
  starts", "no assistant bubble arrives for the canceled turn". A negative
  proved by not-looking is not a proof, so the driver looks.
  """
  @spec settle(t(), non_neg_integer()) :: t()
  def settle(client, duration_ms) do
    deadline = System.monotonic_time(:millisecond) + duration_ms
    drain(client, deadline)
  end

  # --- HTTP control plane -----------------------------------------------------

  @doc "GET a JSON route with the device bearer; returns {status, decoded_body}."
  @spec get(t(), String.t(), keyword() | [{String.t(), term()}]) :: {integer(), term()}
  def get(client, path, query \\ []) do
    request(client, :get, path <> query_string(query), nil)
  end

  @doc "POST a JSON body with the device bearer; returns {status, decoded_body}."
  @spec post_json(t(), String.t(), map()) :: {integer(), term()}
  def post_json(client, path, body), do: request(client, :post, path, body)

  @doc "PATCH a JSON body with the device bearer; returns {status, decoded_body}."
  @spec patch_json(t(), String.t(), map()) :: {integer(), term()}
  def patch_json(client, path, body), do: request(client, :patch, path, body)

  @doc "DELETE with a JSON body with the device bearer; returns {status, decoded_body}."
  @spec delete_json(t(), String.t(), map()) :: {integer(), term()}
  def delete_json(client, path, body), do: request(client, :delete, path, body)

  @doc """
  POSTs JSON with a DIFFERENT bearer than the device token — the org cliToken
  for `/agent/dispatch`, which is the credential Chat and the reference CLI use.
  """
  @spec post_json_as(t(), String.t(), String.t(), map()) :: {integer(), term()}
  def post_json_as(client, token, path, body) do
    request(%{client | token: token}, :post, path, body)
  end

  defp request(client, method, path, body),
    do: http(client.host, client.port, client.token, method, path, body)

  defp http(host, port, token, method, path, body) do
    case http_raw(host, port, token, method, path, body) do
      {0, _headers, error} -> {0, error}
      {status, _headers, response} -> {status, decode_body(response)}
    end
  end

  defp http_raw(host, port, token, method, path, body) do
    _ = Application.ensure_all_started(:inets)
    url = ~c"http://#{host}:#{port}#{path}"
    # The sim client is a CLI client and the wire refuses one that will not say what
    # it is (42f7bd5). Sourced from the gateway's own requirement rather than a
    # literal, so a version bump cannot leave this claiming something untrue.
    headers =
      [{~c"x-tightbeam-cli-version", to_charlist(Tightbeam.CliCompatibility.required_version())}] ++
        if is_binary(token), do: [{~c"authorization", ~c"Bearer #{token}"}], else: []

    request =
      case body do
        nil -> {url, headers}
        {type, bytes} -> {url, headers, to_charlist(type), bytes}
        _ -> {url, headers, ~c"application/json", JSON.encode!(body)}
      end

    case :httpc.request(method, request, [{:timeout, @http_timeout_ms}], body_format: :binary) do
      {:ok, {{_version, status, _reason}, headers, response}} ->
        {status, headers, response}

      {:error, reason} ->
        {0, [], %{"error" => %{"code" => "transport", "message" => inspect(reason)}}}
    end
  end

  defp decode_body(""), do: nil

  defp decode_body(body) do
    case JSON.decode(body) do
      {:ok, decoded} -> decoded
      _ -> body
    end
  end

  defp query_string([]), do: ""

  defp query_string(query) do
    "?" <>
      Enum.map_join(query, "&", fn {key, value} ->
        "#{key}=#{URI.encode_www_form(to_string(value))}"
      end)
  end

  # --- frame pump -------------------------------------------------------------

  defp await_until(client, watermark, predicate, deadline) do
    case find(client, watermark, predicate) do
      nil ->
        remaining = deadline - System.monotonic_time(:millisecond)

        cond do
          client.closed -> {:error, :closed, client}
          remaining <= 0 -> {:error, :timeout, client}
          true -> pump(client, watermark, predicate, deadline, remaining)
        end

      frame ->
        {:ok, frame, client}
    end
  end

  defp pump(client, watermark, predicate, deadline, remaining) do
    case WS.recv(client.ws, remaining) do
      {:ok, {:text, body}, ws} ->
        client = %{client | ws: ws} |> record(body)
        await_until(client, watermark, predicate, deadline)

      {:ok, :closed, ws} ->
        {:error, :closed, %{client | ws: ws, closed: true}}

      {:error, :timeout, ws} ->
        {:error, :timeout, %{client | ws: ws}}

      {:error, reason, ws} ->
        {:error, reason, %{client | ws: ws, closed: true}}
    end
  end

  defp drain(client, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if client.closed or remaining <= 0 do
      client
    else
      case WS.recv(client.ws, remaining) do
        {:ok, {:text, body}, ws} -> %{client | ws: ws} |> record(body) |> drain(deadline)
        {:ok, :closed, ws} -> %{client | ws: ws, closed: true}
        {:error, :timeout, ws} -> %{client | ws: ws}
        {:error, _reason, ws} -> %{client | ws: ws, closed: true}
      end
    end
  end

  # Heartbeats carry no state; keeping them out of the log keeps positions in
  # it meaningful to the oracles that compare them.
  defp record(client, body) do
    case JSON.decode(body) do
      {:ok, %{"type" => "heartbeat"}} ->
        client

      {:ok, frame} when is_map(frame) ->
        %{client | frames: client.frames ++ [Map.put(frame, "receivedAt", now_ms())]}

      _ ->
        %{client | frames: client.frames ++ [%{"type" => "__undecodable__", "raw" => body}]}
    end
  end

  defp now_ms, do: System.system_time(:millisecond)
end
