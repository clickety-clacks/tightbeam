defmodule Tightbeam.E2E.Chat do
  @moduledoc """
  The real Tightbeam Chat server, for a test that follows a Chat link.

  `start!/2` runs the server from the Tightbeam Chat release marked latest,
  the release `tightbeam setup` installs. The tarball is fetched once per run
  and checked against that release's `SHA256SUMS`, as setup checks it. The
  server runs from the release's own `server/chat-server.mjs`, configured with
  the variables setup gives it (`CHAT_PUBLIC_ORIGIN`,
  `CHAT_DEFAULT_GATEWAY_ORIGIN`, `CHAT_DEFAULT_SESSION_KEY`,
  `CHAT_DEFAULT_PRINCIPAL_KEY` and `TIGHTBEAM_BASE_DIR`). One difference: the
  release's own entry point always listens on port 4178, so a small launcher
  imports the same `createChatServer` and listens on a free loopback port, so
  tests can run side by side.

  The requests here are the ones the Chat page makes in a browser: the page
  and `chat-config.json`, the conversation's detail through
  `/__chat/api/sessions/<key>`, and a message through
  `/__chat/agent/dispatch`, each with the page's own `Origin`.
  """

  @releases "https://github.com/clickety-clacks/tightbeam-chat/releases"
  @lock :tightbeam_e2e_chat_release

  @doc """
  Starts Chat for the sandbox's gateway. `main` and `admin` are the Main
  session and the user Chat acts for. Returns a handle with `:origin`
  (`http://127.0.0.1:<port>/`) and `:tag`; the server is stopped when the
  test exits.
  """
  def start!(sandbox, %{main: main, admin: admin}) do
    release = release!()
    port = free_port()
    origin = "http://127.0.0.1:#{port}/"
    dir = Path.join(sandbox.dir, "chat")
    File.mkdir_p!(dir)
    File.mkdir_p!(Path.join(sandbox.dir, "evidence"))
    launcher = Path.join(dir, "launch-chat.mjs")

    File.write!(launcher, """
    import { createChatServer } from #{JSON.encode!(Path.join(release.root, "server/chat-server.mjs"))};
    const server = createChatServer({ rootDir: #{JSON.encode!(release.root)} });
    server.listen(Number(process.env.E2E_CHAT_PORT), '127.0.0.1', () => console.log('chat listening'));
    """)

    node = System.find_executable("node") || raise "no node on PATH for the Chat server"
    # Kept as evidence when the test fails.
    log = Path.join([sandbox.dir, "evidence", "chat.log"])

    env = [
      {"HOME", sandbox.home},
      {"TMPDIR", sandbox.tmp},
      {"E2E_CHAT_PORT", Integer.to_string(port)},
      {"CHAT_PUBLIC_ORIGIN", origin},
      {"CHAT_DEFAULT_GATEWAY_ORIGIN", "http://127.0.0.1:#{sandbox.port}"},
      {"CHAT_DEFAULT_SESSION_KEY", main},
      {"CHAT_DEFAULT_PRINCIPAL_KEY", admin},
      {"TIGHTBEAM_BASE_DIR", sandbox.base}
    ]

    port_ref =
      Port.open({:spawn_executable, node}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        args: [launcher],
        cd: dir,
        env: Enum.map(env, fn {k, v} -> {String.to_charlist(k), String.to_charlist(v)} end)
      ])

    {:os_pid, os_pid} = Port.info(port_ref, :os_pid)
    ExUnit.Callbacks.on_exit({:chat, os_pid}, fn -> System.cmd("kill", ["#{os_pid}"]) end)
    forward(port_ref, log, "chat listening", 30_000)

    %{origin: origin, port: port, tag: release.tag, log: log}
  end

  # Writes the server's output to `log` until `ready` appears in it.
  defp forward(port_ref, log, ready, timeout_ms) do
    receive do
      {^port_ref, {:data, data}} ->
        File.write!(log, data, [:append])

        if File.read!(log) =~ ready do
          # Keep draining output so the server never blocks on a full pipe.
          owner = self()

          pid =
            spawn(fn ->
              Process.monitor(owner)
              drain(port_ref, log)
            end)

          Port.connect(port_ref, pid)
          :ok
        else
          forward(port_ref, log, ready, timeout_ms)
        end

      {^port_ref, {:exit_status, status}} ->
        raise "the Chat server exited #{status} before listening: #{File.read!(log)}"
    after
      timeout_ms -> raise "the Chat server did not start: #{File.read!(log)}"
    end
  end

  defp drain(port_ref, log) do
    receive do
      {^port_ref, {:data, data}} ->
        File.write!(log, data, [:append])
        drain(port_ref, log)

      {^port_ref, {:exit_status, _}} ->
        :ok

      {:DOWN, _, _, _, _} ->
        :ok
    end
  end

  @doc "GET a Chat URL (absolute) as the Chat page does. Returns `{status, body}`."
  def get(chat, url), do: request(chat, :get, url, nil)

  @doc "GET a path under the Chat origin with a query, decoding JSON."
  def get_json(chat, path, query) do
    {status, body} = get(chat, url(chat, path, query))
    {status, decode(body)}
  end

  @doc "POST JSON to a path under the Chat origin with a query, decoding JSON."
  def post_json(chat, path, query, body) do
    {status, reply} = request(chat, :post, url(chat, path, query), JSON.encode!(body))
    {status, decode(reply)}
  end

  @doc """
  Sends `content` to `session` the way the Chat page sends a person's message:
  `POST /__chat/agent/dispatch?gateway=<gateway>`, verb `post`, as the
  configured user and device from `chat-config.json`. Returns
  `{:ok, client_message_id}` or `{:error, {status, body}}`.
  """
  def send_message(chat, gateway, session, content) do
    {200, config} = get_json(chat, "chat-config.json", [])
    id = "c_e2e_#{System.unique_integer([:positive, :monotonic])}"

    body = %{
      "verb" => "post",
      "asUser" => config["principalKey"],
      "sessionKey" => session,
      "params" => %{
        "clientMessageId" => id,
        "deviceId" => config["deviceId"],
        "content" => content,
        "attachments" => []
      }
    }

    case post_json(chat, "__chat/agent/dispatch", [{"gateway", gateway}], body) do
      {200, _} -> {:ok, id}
      other -> {:error, other}
    end
  end

  defp url(chat, path, []), do: chat.origin <> path
  defp url(chat, path, query), do: chat.origin <> path <> "?" <> URI.encode_query(query)

  defp request(chat, method, url, body) do
    _ = Application.ensure_all_started(:inets)
    origin = String.trim_trailing(chat.origin, "/")
    headers = [{~c"origin", String.to_charlist(origin)}, {~c"accept", ~c"*/*"}]

    req =
      case method do
        :get -> {String.to_charlist(url), headers}
        :post -> {String.to_charlist(url), headers, ~c"application/json", body}
      end

    case :httpc.request(method, req, [timeout: 30_000], body_format: :binary) do
      {:ok, {{_, status, _}, _headers, reply}} -> {status, reply}
      {:error, reason} -> {:error, reason}
    end
  end

  defp decode(body) when is_binary(body) do
    case JSON.decode(body) do
      {:ok, value} -> value
      _ -> body
    end
  end

  defp decode(other), do: other

  # The latest Chat release, fetched and checked once per run.
  defp release! do
    root = Path.join(Tightbeam.E2E.config().run_root, "chat-release")

    :global.trans({@lock, self()}, fn ->
      case File.read(Path.join(root, "tag")) do
        {:ok, tag} ->
          %{root: Path.join(root, "release"), tag: tag}

        {:error, :enoent} ->
          fetch!(root)
      end
    end)
  end

  defp fetch!(root) do
    File.rm_rf!(root)
    File.mkdir_p!(root)
    sums = Path.join(root, "SHA256SUMS")
    download!("#{@releases}/latest/download/SHA256SUMS", sums)

    entries =
      sums
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.map(&String.split(&1, ~r/\s+\*?/, parts: 2))
      |> Enum.filter(&match?([_, name] when is_binary(name), &1))
      |> Enum.filter(fn [_, name] -> name =~ ~r/^tightbeam-chat-v\d+\.\d+\.\d+\.tar\.gz$/ end)

    [[expected, name]] =
      case entries do
        [_] -> entries
        _ -> raise "the Chat release must list one package checksum: #{File.read!(sums)}"
      end

    tag =
      name |> String.replace_prefix("tightbeam-chat-", "") |> String.replace_suffix(".tar.gz", "")

    tarball = Path.join(root, name)
    download!("#{@releases}/download/#{tag}/#{name}", tarball)
    digest = :crypto.hash(:sha256, File.read!(tarball)) |> Base.encode16(case: :lower)

    if digest != String.downcase(expected) do
      raise "the Chat package #{name} does not match its SHA256SUMS"
    end

    release = Path.join(root, "release")
    File.mkdir_p!(release)
    {_, 0} = System.cmd("tar", ["-xzf", tarball, "-C", release], stderr_to_stdout: true)
    File.write!(Path.join(root, "tag"), tag)
    %{root: release, tag: tag}
  end

  defp download!(url, path) do
    case System.cmd("curl", ["-fsSL", "--retry", "3", "-o", path, url], stderr_to_stdout: true) do
      {_, 0} -> :ok
      {out, code} -> raise "could not download #{url} (curl exit #{code}): #{out}"
    end
  end

  defp free_port do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1}, reuseaddr: true)
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    port
  end
end
