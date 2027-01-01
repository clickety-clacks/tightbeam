defmodule Tightbeam.E2E.GithubSimulator do
  @moduledoc false
  def script(dir) do
    """
    #!/usr/bin/env python3
    import json, os, sys
    root = #{JSON.encode!(dir)}
    args = sys.argv[1:]
    if len(args) < 2 or args[0] != "api":
        sys.stderr.write("unsupported gh call: " + " ".join(args) + "\\n")
        sys.exit(2)
    path = args[1].split("?")[0]
    with open(os.path.join(root, "github.json")) as handle:
        answers = json.load(handle)
    counts_path = os.path.join(root, "github-reads.json")
    try:
        with open(counts_path) as handle:
            counts = json.load(handle)
    except (OSError, ValueError):
        counts = {}
    n = counts.get(path, 0)
    counts[path] = n + 1
    with open(counts_path + ".tmp", "w") as handle:
        json.dump(counts, handle)
    os.replace(counts_path + ".tmp", counts_path)
    with open(os.path.join(root, "github.log"), "a") as log:
        log.write(path + "\\n")
    if path not in answers:
        sys.stderr.write("gh: Not Found (HTTP 404)\\n")
        sys.exit(1)
    answer = answers[path]
    if isinstance(answer, dict) and list(answer) == ["__reads__"]:
        answer = answer["__reads__"][min(n, len(answer["__reads__"]) - 1)]
    print(json.dumps(answer))
    """
  end

end
