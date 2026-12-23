defmodule Tightbeam.Identity.GithubSource do
  @moduledoc """
  A kungfu bundle hosted on GitHub: parses the address a person gives
  `tightbeam learn` and fetches the bundle's files at one exact commit.

  Git reads the repository with the gateway host's own Git setup. A GitHub
  sign-in Tightbeam already banked (`tightbeam onboard github`), or else the
  host's own `gh` sign-in, is offered to Git through gh's credential helper, so
  no credential is read, stored or recorded here.
  """

  alias Tightbeam.GithubAuth

  @type t :: %{
          repo: String.t(),
          path: String.t() | nil,
          ref: String.t() | nil,
          commit: String.t() | nil
        }

  @usage "use owner/repo, owner/repo/path or https://github.com/owner/repo, " <>
           "with an optional @tag, @branch or @commit"

  @doc "Whether a learn argument names a GitHub source; a shipped bundle's name has no slash."
  @spec source?(String.t()) :: boolean()
  def source?(value) when is_binary(value), do: String.contains?(value, "/")

  @doc "Parse a GitHub source. `commit` is nil until the source is fetched."
  @spec parse!(String.t()) :: t()
  def parse!(value) when is_binary(value) do
    {address, ref} =
      case String.split(value, "@", parts: 2) do
        [address] -> {address, nil}
        [address, ref] -> {address, ref}
      end

    {ref, segments} =
      address
      |> String.replace(~r{^(https://)?(www\.)?github\.com/}i, "")
      |> String.trim_trailing("/")
      |> String.split("/")
      |> tree_url_ref(ref)

    with [owner, repo | path] <- segments,
         repo = String.replace_suffix(repo, ".git", ""),
         true <- Regex.match?(~r/^[A-Za-z0-9][A-Za-z0-9-]*$/, owner),
         true <- Regex.match?(~r/^[A-Za-z0-9_.-]+$/, repo) and repo not in [".", ".."],
         true <- Enum.all?(path, &(&1 not in ["", ".", ".."])),
         true <- ref != "" do
      %{
        repo: "https://github.com/#{owner}/#{repo}",
        path: if(path != [], do: Enum.join(path, "/")),
        ref: ref,
        commit: nil
      }
    else
      # The value is not repeated: a pasted URL can carry a credential.
      _ -> raise ArgumentError, "not a GitHub kungfu source; #{@usage}"
    end
  end

  # The address GitHub shows for a folder: owner/repo/tree/<ref>/<path>.
  defp tree_url_ref([owner, repo, "tree", tree_ref | path], nil),
    do: {tree_ref, [owner, repo | path]}

  defp tree_url_ref(segments, ref), do: {ref, segments}

  @doc "The source as a person would type it."
  @spec describe(t()) :: String.t()
  def describe(source) do
    path = if source.path, do: "/" <> source.path, else: ""
    ref = if source.ref, do: "@" <> source.ref, else: ""
    String.replace_prefix(source.repo, "https://github.com/", "") <> path <> ref
  end

  @doc "Whether two sources name the same folder of the same repository, at any ref."
  @spec same_place?(t(), t()) :: boolean()
  def same_place?(left, right) do
    String.downcase(left.repo) == String.downcase(right.repo) and left.path == right.path
  end

  @doc """
  Fetch the source into `into`, which must not exist yet. Returns the bundle's
  directory and the source with its exact commit.
  """
  @spec fetch!(t(), String.t(), String.t()) :: {String.t(), t()}
  def fetch!(source, base_dir, into) do
    File.mkdir_p!(into)
    git_dir = Path.join(into, "repository")
    files = Path.join(into, "files")
    File.mkdir_p!(files)
    env = env(base_dir)

    clone!(source, git_dir, env)
    commit = resolve!(source, git_dir, env)
    manifest = Path.join(source.path || "", "manifest.toml")

    unless match?({_, 0}, git(["cat-file", "-e", "#{commit}:#{manifest}"], git_dir, env)) do
      raise ArgumentError,
            "#{describe(source)} is not a kungfu bundle: it has no #{manifest} at #{commit}"
    end

    pathspec = if source.path, do: ":(literal)#{source.path}", else: "."

    checkout = ["--git-dir=#{git_dir}", "--work-tree=.", "checkout", commit, "--", pathspec]

    case git(checkout, files, env) do
      {_output, 0} -> :ok
      {output, _status} -> raise ArgumentError, failure(source, output)
    end

    {Path.join(files, source.path || ""), %{source | commit: commit}}
  end

  # HTTPS first. A host whose GitHub access is an SSH key has no HTTPS
  # credential, so the same repository is then tried over SSH.
  defp clone!(source, git_dir, env) do
    ssh = String.replace_prefix(source.repo, "https://github.com/", "git@github.com:") <> ".git"

    case clone(source.repo <> ".git", git_dir, env) do
      {_output, 0} ->
        :ok

      {https_output, _status} ->
        File.rm_rf!(git_dir)

        case clone(ssh, git_dir, env) do
          {_output, 0} ->
            :ok

          _ ->
            raise ArgumentError,
                  failure(source, https_output) <>
                    ". For a private repository, sign this host in with `tightbeam onboard github`"
        end
    end
  end

  # Blobs are fetched only for the bundle's own files, at checkout.
  defp clone(url, git_dir, env) do
    git(
      ["clone", "--quiet", "--bare", "--filter=blob:none"] ++
        credential_helper() ++ [url, git_dir],
      Path.dirname(git_dir),
      env
    )
  end

  defp credential_helper do
    if System.find_executable("gh"),
      do: ["-c", "credential.https://github.com.helper=!gh auth git-credential"],
      else: []
  end

  defp resolve!(%{ref: nil} = source, git_dir, env), do: resolve!(source, ["HEAD"], git_dir, env)

  defp resolve!(%{ref: ref} = source, git_dir, env) do
    commit = if Regex.match?(~r/^[0-9a-fA-F]{4,64}$/, ref), do: [ref], else: []
    resolve!(source, ["refs/tags/#{ref}", "refs/heads/#{ref}"] ++ commit, git_dir, env)
  end

  defp resolve!(source, candidates, git_dir, env) do
    Enum.find_value(candidates, fn candidate ->
      case git(["rev-parse", "--quiet", "--verify", "#{candidate}^{commit}"], git_dir, env) do
        {output, 0} -> output |> String.split("\n", trim: true) |> List.last()
        _ -> nil
      end
    end) ||
      raise(
        ArgumentError,
        "#{describe(%{source | ref: nil})} has no tag, branch or commit #{source.ref || "HEAD"}"
      )
  end

  defp failure(source, output),
    do: "could not fetch #{describe(source)}: #{GithubAuth.scrub_detail(output)}"

  defp git(args, dir, env),
    do: System.cmd("git", args, cd: dir, env: env, stderr_to_stdout: true)

  defp env(base_dir) do
    banked =
      if File.regular?(Path.join(GithubAuth.config_dir(base_dir), "hosts.yml")),
        do: GithubAuth.env(base_dir),
        else: []

    [{"GIT_TERMINAL_PROMPT", "0"} | banked]
  end
end
