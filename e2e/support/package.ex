defmodule Tightbeam.E2E.Package do
  @moduledoc """
  Package intake: turns `--package <source>` into one verified tarball and its
  extracted package directory.

  Sources:

  - `candidate:<run-id>` — the release-candidate stage artifact of that
    `release-candidate.yml` run, downloaded with `gh` and checked against the
    artifact's own `SHA256SUMS`.
  - `tag:<vX.Y.Z+N>` — the published release asset, checked against the
    release's `SHA256SUMS`.
  - `file:<path.tgz>` — a local tarball. It is hashed; when a `SHA256SUMS`
    sits beside it and lists it, it is checked against that too. A local file
    is never release evidence: only `candidate:` and `tag:` packages are.
  - `build:<git-sha>` — assembled from that commit with `packaging/assemble.sh`
    in a scratch clone. Never valid release evidence; the result says so.

  The package sha256 is the identity of every result. A mismatch against
  `SHA256SUMS` refuses the run.
  """

  @default_repository "clickety-clacks/tightbeam"

  defstruct [
    :source,
    :kind,
    :ref,
    :tarball,
    :sha256,
    :sums_verified,
    :release_evidence,
    :commit,
    :tag,
    :version,
    :candidate_linux_sha256,
    :dir,
    :platform
  ]

  @doc "The host's package platform name, as the release assets spell it."
  def platform do
    os = :os.type() |> elem(1) |> Atom.to_string()

    arch =
      case String.trim(elem(System.cmd("uname", ["-m"]), 0)) do
        "arm64" -> "aarch64"
        other -> other
      end

    "#{os}-#{arch}"
  end

  @doc "Resolves, verifies and extracts `spec` under `work_dir`."
  def resolve!(spec, work_dir, repo_root, out_dir) do
    {kind, ref} =
      case String.split(spec, ":", parts: 2) do
        [kind, ref] when kind in ~w(candidate tag file build) and ref != "" ->
          {kind, ref}

        _ ->
          raise ArgumentError,
                "--package must be candidate:RUN_ID, tag:vX.Y.Z+N, file:PATH.tgz or build:GIT_SHA (got #{inspect(spec)})"
      end

    platform = platform()
    download = Path.join(work_dir, "package-download")
    File.mkdir_p!(download)

    package =
      fetch!(kind, ref, download, repo_root, platform, out_dir)
      |> Map.merge(%{source: spec, kind: kind, ref: ref, platform: platform})

    package = %{package | sha256: sha256_file(package.tarball)}

    if package.sums_verified == :pending do
      verify_against_sums!(package)
    end

    package = %{package | sums_verified: package.sums_verified in [true, :pending]}
    extract!(package, work_dir, repo_root)
  end

  defp fetch!("candidate", run_id, download, _repo_root, platform, _out_dir) do
    unless run_id =~ ~r/^\d+$/,
      do: raise(ArgumentError, "candidate run id must be numeric: #{run_id}")

    names =
      gh!([
        "api",
        "--paginate",
        "repos/#{repository()}/actions/runs/#{run_id}/artifacts",
        "--jq",
        ".artifacts[].name"
      ])
      |> String.split("\n", trim: true)

    # Prefer the complete stage (both platforms, so the Linux tgz hash that
    # scopes release facts is available everywhere); fall back to this
    # platform's own stage.
    name =
      Enum.find(names, &(&1 =~ ~r/^release-candidate-stage-[0-9a-f]{40}$/)) ||
        Enum.find(
          names,
          &(&1 =~ ~r/^release-candidate-stage-[0-9a-f]{40}-#{Regex.escape(platform)}$/)
        ) ||
        raise "run #{run_id} has no release-candidate-stage artifact (artifacts: #{Enum.join(names, ", ")})"

    gh!(["run", "download", run_id, "-R", repository(), "-n", name, "-D", download])
    sums_package(download, platform, true)
  end

  defp fetch!("tag", tag, download, _repo_root, platform, _out_dir) do
    gh!([
      "release",
      "download",
      tag,
      "-R",
      repository(),
      "-D",
      download,
      "-p",
      "SHA256SUMS",
      "-p",
      "release-provenance.json",
      "-p",
      "tightbeam-*-#{platform}-*.tgz",
      "-p",
      "tightbeam-*-linux-x86_64-*.tgz"
    ])

    sums_package(download, platform, true)
  end

  defp fetch!("file", path, _download, _repo_root, _platform, _out_dir) do
    path = Path.expand(path)
    unless File.regular?(path), do: raise("no package file at #{path}")
    sums = Path.join(Path.dirname(path), "SHA256SUMS")

    listed? =
      File.regular?(sums) and
        Enum.any?(read_sums(sums), fn {_sha, name} -> name == Path.basename(path) end)

    %__MODULE__{
      tarball: path,
      sums_verified: if(listed?, do: :pending, else: false),
      release_evidence: false
    }
  end

  defp fetch!("build", sha, download, repo_root, _platform, out_dir) do
    unless sha =~ ~r/^[0-9a-f]{7,40}$/,
      do: raise(ArgumentError, "build: needs a git sha, got #{sha}")

    clone = Path.join(download, "build-clone")

    run!(
      "sh",
      [
        "-c",
        "umask 022 && exec git clone --quiet --no-checkout \"$1\" \"$2\"",
        "sh",
        repo_root,
        clone
      ],
      download
    )

    # The commit may exist only on the remote (a branch not fetched here).
    case System.cmd("git", ["cat-file", "-e", sha <> "^{commit}"],
           cd: clone,
           stderr_to_stdout: true
         ) do
      {_, 0} -> :ok
      _ -> run!("git", ["fetch", "--quiet", "https://github.com/#{repository()}.git", sha], clone)
    end

    # packaging/assemble.sh requires umask 022 and group-unwritable files in
    # the checkout, so check out and assemble under that umask whatever the
    # runner's default is.
    run!("sh", ["-c", "umask 022 && git checkout --quiet --detach \"$1\"", "sh", sha], clone)
    IO.puts("e2e: assembling build:#{sha} in a scratch clone (never release evidence)")
    # The whole assembly log goes to OUT: a failure's cause is often far above
    # the compiler warnings at its end.
    log = Path.join(out_dir, "build-assemble.log")

    case System.cmd(
           "sh",
           ["-c", "umask 022 && mix deps.get && exec sh packaging/assemble.sh"],
           cd: clone,
           stderr_to_stdout: true
         ) do
      {output, 0} ->
        File.write!(log, output)

      {output, code} ->
        File.write!(log, output)

        raise "packaging/assemble.sh failed (exit #{code}); full log: #{log}\n" <>
                (output |> String.split("\n") |> Enum.take(-8) |> Enum.join("\n"))
    end

    [tarball] = Path.wildcard(Path.join(clone, "_build/npm/tightbeam-*.tgz"))
    %__MODULE__{tarball: tarball, sums_verified: false, release_evidence: false}
  end

  defp sums_package(download, platform, evidence?) do
    sums = Path.join(download, "SHA256SUMS")
    unless File.regular?(sums), do: raise("downloaded package has no SHA256SUMS in #{download}")

    tarball =
      case Path.wildcard(Path.join(download, "tightbeam-*-#{platform}-*.tgz")) do
        [one] -> one
        other -> raise "expected one #{platform} package in #{download}, found #{inspect(other)}"
      end

    linux =
      Enum.find_value(read_sums(sums), fn {sha, name} ->
        if name =~ ~r/^tightbeam-.*-linux-x86_64-.*\.tgz$/, do: sha
      end)

    %__MODULE__{
      tarball: tarball,
      sums_verified: :pending,
      release_evidence: evidence?,
      candidate_linux_sha256: linux
    }
  end

  defp verify_against_sums!(package) do
    sums = Path.join(Path.dirname(package.tarball), "SHA256SUMS")
    name = Path.basename(package.tarball)

    case Enum.find(read_sums(sums), fn {_sha, listed} -> listed == name end) do
      {expected, _} when expected == package.sha256 ->
        :ok

      {expected, _} ->
        raise "package #{name} sha256 #{package.sha256} does not match SHA256SUMS #{expected}; refusing to test it"

      nil ->
        raise "SHA256SUMS does not list #{name}; refusing to test it"
    end
  end

  defp read_sums(path) do
    path
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.flat_map(fn line ->
      case Regex.run(~r/^([0-9a-f]{64})\s+\*?(.+)$/, String.trim(line)) do
        [_, sha, name] -> [{sha, Path.basename(name)}]
        _ -> []
      end
    end)
  end

  defp extract!(package, work_dir, repo_root) do
    root = Path.join(work_dir, "package")
    File.mkdir_p!(root)
    File.chmod!(root, 0o700)

    run!(
      "python3",
      [Path.join(repo_root, "packaging/extract-payload.py"), package.tarball, root],
      work_dir
    )

    dir = Path.join(root, "tightbeam")

    for bin <- ~w(bin/tightbeam-gateway bin/tightbeam) do
      unless File.regular?(Path.join(dir, bin)), do: raise("package has no #{bin}")
    end

    provenance = read_json(Path.join(dir, "release-provenance.json"))
    setup = read_json(Path.join(dir, "setup-build.json"))
    version = read_json(Path.join(dir, "package.json"))["version"]

    commit =
      if package.kind == "build",
        do:
          String.trim(
            elem(
              System.cmd("git", ["rev-parse", "HEAD"],
                cd: Path.join(work_dir, "package-download/build-clone")
              ),
              0
            )
          ),
        else: provenance["commit"] || setup["commit"]

    %{
      package
      | dir: dir,
        commit: commit,
        tag: provenance["tag"] || setup["tag"],
        version: version
    }
  end

  defp read_json(path) do
    with {:ok, bytes} <- File.read(path), {:ok, map} when is_map(map) <- JSON.decode(bytes) do
      map
    else
      _ -> %{}
    end
  end

  @doc """
  The tag of the newest published stable release older than `package`: the
  release a user upgrades from. A package that is itself a published tag gets
  its predecessor. Drafts, prereleases and releases whose notes open with a
  quoted do-not-install warning (docs/RELEASE_TRAIN.md) are skipped. Releases
  are ordered by their `vX.Y.Z+N` tags; `package.tag` places the package among
  them. Raises when there is no such release or the list cannot be read.
  """
  def previous_release!(package) do
    own =
      order(package.tag) ||
        raise "the package under test names no vX.Y.Z+N tag (#{inspect(package.tag)}), " <>
                "so no previous release can be chosen"

    gh!([
      "api",
      "--paginate",
      "repos/#{repository()}/releases",
      "--jq",
      ".[] | [.tag_name, .draft, .prerelease, (.body // \"\")] | @json"
    ])
    |> String.split("\n", trim: true)
    |> Enum.map(&JSON.decode!/1)
    |> Enum.flat_map(fn [tag, draft, prerelease, body] ->
      key = order(tag)

      if key && key < own && not draft && not prerelease && not do_not_install?(body),
        do: [{key, tag}],
        else: []
    end)
    |> Enum.max(fn -> raise "no published stable release older than #{package.tag}" end)
    |> elem(1)
  end

  defp order(tag) when is_binary(tag) do
    case Regex.run(~r/^v(\d+)\.(\d+)\.(\d+)\+(\d+)$/, tag, capture: :all_but_first) do
      nil -> nil
      parts -> parts |> Enum.map(&String.to_integer/1) |> List.to_tuple()
    end
  end

  defp order(_tag), do: nil

  # The warning sits at the top of the notes as a quoted callout.
  defp do_not_install?(body) do
    first = body |> String.trim_leading() |> String.split(~r/\r?\n\s*\r?\n/, parts: 2) |> hd()
    String.starts_with?(first, ">") and first =~ ~r/do not install/i
  end

  @doc "Lowercase hex sha256 of a file."
  def sha256_file(path) do
    path
    |> File.stream!(65_536)
    |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end

  @doc "The GitHub repository packages are read from."
  def repository, do: System.get_env("GITHUB_REPOSITORY") || @default_repository

  defp gh!(args) do
    case System.cmd("gh", args, stderr_to_stdout: true) do
      {out, 0} ->
        out

      {out, code} ->
        raise "gh #{Enum.join(Enum.take(args, 3), " ")} failed (#{code}): #{String.trim(out)}"
    end
  end

  defp run!(cmd, args, cd) do
    case System.cmd(cmd, args, cd: cd, stderr_to_stdout: true) do
      {_out, 0} ->
        :ok

      {out, code} ->
        raise "#{cmd} #{Enum.join(args, " ")} failed (#{code}):\n#{String.slice(out, -4000, 4000)}"
    end
  end
end
