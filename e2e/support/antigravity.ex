defmodule Tightbeam.E2E.Antigravity do
  @moduledoc """
  The real Antigravity CLI for a test, signed in with a placeholder, and a
  stand-in for Google's sign-in in front of it.
  """

  import ExUnit.Assertions

  alias Tightbeam.E2E

  @doc """
  The pinned agy release for this platform, fetched once per run from its pinned
  URL (outside the sandbox) and checked against the checksums in
  priv/antigravity/releases.json, as the gateway's own provisioning does.
  `root` is the run's scratch root; the run configuration's by default.
  """
  def install!(root \\ E2E.config().run_root) do
    release = release!()
    dir = Path.join([root, "antigravity-cli", release["version"]])
    agy = Path.join(dir, "agy")

    :global.trans({__MODULE__, :install}, fn ->
      unless File.regular?(agy) and digest(agy, :sha256) == release["sha256"] do
        File.mkdir_p!(dir)
        archive = Path.join(dir, "release.tar.gz")
        curl = System.find_executable("curl") || flunk("no curl on PATH")

        {out, code} =
          System.cmd(curl, ["-fsSL", "--max-time", "600", "-o", archive, release["url"]],
            stderr_to_stdout: true
          )

        assert code == 0, "downloading agy failed (exit #{code}): #{out}"
        assert digest(archive, :sha512) == release["sha512"], "agy archive checksum mismatch"

        extracted = Path.join(dir, "antigravity")
        File.rm(extracted)

        :ok =
          :erl_tar.extract(String.to_charlist(archive), [
            :compressed,
            {:cwd, String.to_charlist(dir)},
            {:files, [~c"antigravity"]}
          ])

        assert digest(extracted, :sha256) == release["sha256"], "agy executable checksum mismatch"
        File.chmod!(extracted, 0o700)
        File.rename!(extracted, agy)
        File.rm!(archive)
      end
    end)

    agy
  end

  @doc """
  Writes an `agy` to `path` whose `--login` has Google's part stood in for, and
  returns the gateway environment that lets Tightbeam run it. Every other command
  is the real pinned agy.

  As agy 1.5.22 does, `--login` prints a link, reads the authorization code the
  person pastes, and exits 1 when there is none. Google cannot be reached, so any
  code gets the placeholder `token`, saved where agy saves its own.

  Tightbeam runs only an `agy` whose checksum it has pinned, and gives a sign-in
  an environment of its own, so the stand-in has to be the pinned file: the
  returned `ERL_FLAGS` pins it, under the real release's version, through the
  setting the gateway has for that.

  Each start of agy as a session engine is recorded in `path <> ".launches"`
  as its process id and home (`launch_home/2`).
  """
  def stand_in_sign_in!(path, token) do
    release = release!()
    File.mkdir_p!(Path.dirname(path))

    File.write!(path, """
    #!/bin/sh
    case " $* " in
      *" --login "*)
        echo "Open this link in a browser to log in with Google:"
        echo "  https://accounts.google.invalid/o/oauth2/auth"
        echo "Then paste the authorization code, and press Enter:"
        read -r code
        if [ -z "$code" ]; then
          echo "login cancelled: no authorization code was entered" >&2
          exit 1
        fi
        umask 077
        printf '%s' '#{token}' > "$HOME/.gemini/antigravity-cli/antigravity-oauth-token"
        exit 0
        ;;
      " acp "*) echo "$$ $HOME" >> '#{path}.launches' ;;
    esac
    exec '#{install!()}' "$@"
    """)

    File.chmod!(path, 0o700)
    pin_env(path, release)
  end

  @doc """
  Writes an `agy` to `path` that runs the real pinned agy unchanged and records
  what Tightbeam and agy say to each other, and returns the gateway environment
  that pins it, as `stand_in_sign_in!/2` does. Nothing is stood in.

  Every start of agy is recorded: its home in `path <> ".launches"`
  (`launch_home/2`), the checksums of the sign-in and settings it starts with
  in `path <> ".profile.<pid>"` (`launch_profile/2`) and its arguments in
  `path <> ".argv.<pid>"` (`runs/1`). A headless (`-p`) run and an `agy --help`
  run also have their exit status, standard output and standard error kept
  (`runs/1`, as `headless`). A start as a
  session engine also has its ACP traffic in `path <> ".acp.<pid>.in"` and
  `".out"` (`acp_messages/1`).
  """
  def recording!(path) do
    release = release!()
    File.mkdir_p!(Path.dirname(path))
    tee = System.find_executable("tee") || flunk("no tee on PATH")
    cksum = System.find_executable("cksum") || flunk("no cksum on PATH")
    agy = install!()

    File.write!(path, """
    #!/bin/sh
    echo "$$ $HOME" >> '#{path}.launches'
    for file in antigravity-oauth-token settings.json; do
      sum=$('#{cksum}' 2>/dev/null < "$HOME/.gemini/antigravity-cli/$file") || sum=
      echo "$file $sum" >> '#{path}.profile.'"$$"
    done
    printf '%s\\n' "$@" > '#{path}.argv.'"$$"
    case " $* " in
      " acp "*)
        '#{tee}' -a '#{path}.acp.'"$$"'.in' | '#{agy}' "$@" | '#{tee}' -a '#{path}.acp.'"$$"'.out'
        exit 0
        ;;
      " --help "|*" -p "*)
        # A headless run, or the option listing a recovery check reads first:
        # keep what it printed and how it exited.
        '#{agy}' "$@" > '#{path}.stdout.'"$$" 2> '#{path}.stderr.'"$$"
        status=$?
        echo "$status" > '#{path}.exit.'"$$"
        cat '#{path}.stdout.'"$$"
        cat '#{path}.stderr.'"$$" >&2
        exit "$status"
        ;;
    esac
    exec '#{agy}' "$@"
    """)

    File.chmod!(path, 0o700)
    pin_env(path, release)
  end

  @doc """
  Every start of the `recording!/1` agy at `path`, as `%{pid:, args:}`.
  """
  def runs(path) do
    prefix = Path.basename(path) <> ".argv."
    dir = Path.dirname(path)
    read = fn kind, pid -> File.read(Path.join(dir, "#{Path.basename(path)}.#{kind}.#{pid}")) end

    for file <- Enum.sort(File.ls!(dir)), String.starts_with?(file, prefix) do
      pid = String.replace_prefix(file, prefix, "")
      args = dir |> Path.join(file) |> File.read!() |> String.split("\n") |> Enum.drop(-1)

      headless =
        case read.("exit", pid) do
          {:ok, status} ->
            %{
              exit: status |> String.trim() |> String.to_integer(),
              stdout: elem(read.("stdout", pid), 1),
              stderr: elem(read.("stderr", pid), 1)
            }

          {:error, _} ->
            nil
        end

      %{pid: pid, args: args, headless: headless}
    end
  end

  @doc """
  The checksums of the sign-in token and settings the `recording!/1` agy at
  `path` found when launch `pid` started, or nil for a file it did not have.
  """
  def launch_profile(path, pid) do
    lines = File.read!("#{path}.profile.#{pid}") |> String.split("\n", trim: true)

    for line <- lines, into: %{} do
      case String.split(line, " ", parts: 2) do
        [file, sum] when sum != "" -> {file, sum}
        [file | _] -> {file, nil}
      end
    end
  end

  @doc """
  The ACP messages a `recording!/1` agy at `path` has exchanged, as
  `%{pid: launch, direction: "in" | "out", message: map}`, in order within
  each launch and direction.
  """
  def acp_messages(path) do
    prefix = Path.basename(path) <> ".acp."
    dir = Path.dirname(path)

    for file <- Enum.sort(File.ls!(dir)),
        String.starts_with?(file, prefix),
        [pid, direction] = file |> String.replace_prefix(prefix, "") |> String.split("."),
        line <- dir |> Path.join(file) |> File.read!() |> String.split("\n", trim: true),
        {:ok, message} <- [JSON.decode(line)],
        do: %{pid: pid, direction: direction, message: message}
  end

  # Pins the agy at `path` under the real release's version, through the
  # setting the gateway has for that.
  defp pin_env(path, release) do
    pin = Map.take(release, ~w(platform version args))
    # Written without quotes or spaces, which ERL_FLAGS would split on.
    pins =
      "~w"
      |> :io_lib.format([%{digest(path, :sha256) => pin}])
      |> to_string()
      |> String.replace(~r/\s/, "")

    [{"ERL_FLAGS", "-tightbeam antigravity_cli_pins #{pins}"}]
  end

  @doc "The home the stand-in's agy process `pid` was started in, or nil."
  def launch_home(path, pid) do
    with {:ok, launches} <- File.read(path <> ".launches") do
      launches
      |> String.split("\n", trim: true)
      |> Enum.map(&String.split(&1, " ", parts: 2))
      |> Enum.find_value(fn [started, home] -> if started == to_string(pid), do: home end)
    else
      {:error, :enoent} -> nil
    end
  end

  defp release! do
    pinned() || flunk("no pinned agy release with a download for #{inspect(platform())}")
  end

  @doc "The pinned agy release with a download for this platform, or nil."
  def pinned do
    releases =
      Path.expand("../../priv/antigravity/releases.json", __DIR__)
      |> File.read!()
      |> JSON.decode!()

    platform = platform()
    Enum.find(releases, &(&1["platform"] == platform and Map.has_key?(&1, "url")))
  end

  defp platform do
    cpu = :erlang.system_info(:system_architecture) |> to_string() |> String.split("-") |> hd()

    case {:os.type(), cpu} do
      {{:unix, :linux}, cpu} when cpu in ["x86_64", "amd64"] -> "linux_x86_64"
      {{:unix, :linux}, cpu} when cpu in ["aarch64", "arm64"] -> "linux_arm64"
      {{:unix, :darwin}, cpu} when cpu in ["aarch64", "arm64"] -> "darwin_arm64"
      other -> other
    end
  end

  defp digest(path, algorithm) do
    path
    |> File.stream!(65_536)
    |> Enum.reduce(:crypto.hash_init(algorithm), &:crypto.hash_update(&2, &1))
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end

  @doc "A Gemini model the CLI lists itself. `cli!` runs the packaged CLI."
  def model(cli!, tries \\ 180), do: hd(models(cli!, tries))

  @doc "The Gemini models the CLI lists itself, once it lists any."
  def models(cli!, tries \\ 180) do
    listed = cli!.(["list"])

    models =
      for %{"model" => "gemini-" <> _ = model} <-
            listed
            |> JSON.decode!()
            |> get_in(["models", E2E.machine(), "antigravity"])
            |> List.wrap(),
          do: model

    case models do
      [_ | _] ->
        models

      [] ->
        assert tries > 0, "agy listed no Gemini model: #{listed}"
        Process.sleep(1_000)
        models(cli!, tries - 1)
    end
  end
end
