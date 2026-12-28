defmodule Tightbeam.ShippedAssetsNeutralTest do
  # Everything under priv/ and identity/ ships in the release and is installed
  # or served to every user: seeded rules, guidance, skills, archetypes, kungfu
  # bundles and defaults. None of it may carry one organization's live record
  # ids, private paths, hosts, accounts or repositories.
  use ExUnit.Case, async: true

  @root Path.expand("..", __DIR__)
  @shipped_dirs ["priv", "identity"]

  # Tightbeam's own public repository is a product reference, not a leak.
  @product_repos ["clickety-clacks/tightbeam"]
  @placeholder_owners ["example", "owner", "repos"]
  @placeholder_domain ~r/(?:^|\.)example\.(?:com|org|net)$|\.(?:example|invalid|test|localhost)$/

  test "shipped priv and identity assets carry no organization-specific identifiers" do
    files = shipped_files()
    assert length(files) > 50, "expected the shipped tree, found #{length(files)} files"

    found =
      Enum.flat_map(files, fn file ->
        text = File.read!(file)

        if String.valid?(text),
          do: Enum.map(findings(text), &"#{Path.relative_to(file, @root)}: #{&1}"),
          else: []
      end)

    assert found == [],
           Enum.join(["Organization-specific content in shipped assets:" | found], "\n")
  end

  test "the scan catches synthetic leaks and keeps placeholders" do
    leaks = [
      "Continue on wi_9c1e5a07 and asg_4b7d2e19-3f0a-4c5e-9d21-6a8b0c3e7f12.",
      "Ask s_7e2a91c4 for the review.",
      "The contract lives at /mnt/team-share/ops/RUNNER.md.",
      "Copy it from /home/pat/src/app/README.md.",
      "Reach the runner at build-7.corp-net.ts.net.",
      "Mail pat@acme.io when done.",
      "Wake agent:main:clawline:pat:main with the result.",
      "Follow github.com/acme/private-app for the release.",
      "See https://github.com/clickety-clacks/tightbeam/blob/0a1b2c3d4e5f60718293a4b5c6d7e8f901234567/README.md."
    ]

    for leak <- leaks, do: assert(findings(leak) != [], "missed: #{leak}")

    placeholders = """
    Read `tightbeam work-item-get wi_<id>` and `attests asg_<id>`.
    A short id prints as asg_0123abcd; dr_12345678-1234-4234-8234-123456789abc is a sample.
    Wake agent:main:clawline:<user>:main. Install from github.com/clickety-clacks/tightbeam.
    Watch github.com/example/widget and api.github.com/repos/example/widget.
    tightbeam user-account-add jira sam@example.com --user sam
    Open <Chat origin>/tuner?session=<key>. Use ~/.tightbeam and /tmp/scratch.
    """

    assert findings(placeholders) == []
  end

  defp shipped_files do
    {out, 0} = System.cmd("git", ["-C", @root, "ls-files", "-z", "--" | @shipped_dirs])

    out
    |> String.split(<<0>>, trim: true)
    |> Enum.map(&Path.join(@root, &1))
    |> Enum.filter(&File.regular?/1)
  end

  defp findings(text) do
    live_ids(text) ++
      matches(text, ~r{/mnt/|/Volumes/[A-Za-z0-9]}, "private mount path") ++
      matches(
        text,
        ~r{/(?:home|Users)/(?!example/|user/|you/|<)[A-Za-z0-9._-]+/},
        "personal home path"
      ) ++
      matches(text, ~r/\.ts\.net\b/, "private tailnet hostname") ++
      emails(text) ++
      matches(
        text,
        ~r/agent:main:[a-z]+:(?!<)[A-Za-z0-9._-]+:main/,
        "concrete user session key"
      ) ++
      github(text)
  end

  # Record ids the substrate mints: a prefix and eight or more hex digits. A
  # run of one repeated digit or an obvious counting sequence is a sample.
  defp live_ids(text) do
    ~r/\b(?:wi|asg|att|art|dr|s|w)_([0-9a-f]{8})(?:-[0-9a-f-]+)?\b/
    |> Regex.scan(text)
    |> Enum.reject(fn [_, hex] -> sample_hex?(hex) end)
    |> Enum.map(fn [id, _] -> "live record id #{id}" end)
  end

  defp sample_hex?(hex) do
    hex in ["12345678", "01234567", "0123abcd", "abcdef01"] or
      String.match?(hex, ~r/^(.)\1+$/)
  end

  defp emails(text) do
    ~r/[A-Za-z0-9._%+-]+@([A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+)/
    |> Regex.scan(text)
    |> Enum.reject(fn [_, domain] ->
      String.match?(domain, @placeholder_domain)
    end)
    |> Enum.map(fn [address, _] -> "email address #{address}" end)
  end

  defp github(text) do
    pinned =
      matches(
        text,
        ~r"github\.com/[^/\s]+/[^/\s]+/(?:blob|tree)/[0-9a-f]{7,40}",
        "pinned link into a repository"
      )

    repos =
      ~r{(?<!api\.)github\.com/([A-Za-z0-9_.-]+)/([A-Za-z0-9_-]+)}
      |> Regex.scan(text)
      |> Enum.reject(fn [_, owner, repo] ->
        owner in @placeholder_owners or "#{owner}/#{repo}" in @product_repos
      end)
      |> Enum.map(fn [link, _, _] -> "repository link #{link}" end)

    pinned ++ repos
  end

  defp matches(text, regex, label),
    do: regex |> Regex.scan(text) |> Enum.map(fn [match | _] -> "#{label} #{match}" end)
end
