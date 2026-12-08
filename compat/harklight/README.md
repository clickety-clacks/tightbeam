# Tightbeam x harklight-agent compatibility check

Runs a Tightbeam package against a `harklight-agent` binary and a published Harklight Server, with
throwaway accounts and scratch directories, and reports pass/fail per operation. No login is used:
the scratch session runs on Tightbeam's local-model provider, answered by a fake model.

    d=$(mktemp -d)
    ./fetch.sh --tightbeam latest "$d/tb"
    ./fetch.sh --agent latest "$d/agent" && tar -xzf "$d"/agent/*.tar.gz -C "$d/agent"
    ./fetch.sh --server latest "$d/server"
    ./fetch.sh --legacy "$d/legacy"
    ./run.sh --tightbeam-package "$d"/tb/*.tgz \
             --agent-binary "$d"/agent/*/harklight-agent \
             --server-tarball "$d"/server/*.tar.gz \
             --legacy-dir "$d/legacy" --out "$d/out"

`--server-version X.Y.Z` can replace `--server-tarball`.

Optional: `--baseline-agent-binary` adds the in-place upgrade from that Agent and back;
`--person-binary` names the Agent that acts as the person (needed when the one under test lacks the
person commands, 0.2.16 and older); `--pi-prefix` reuses an installed pi CLI; `--sender-prefix P` makes the run send as `Pcompat` and
`Plegacy` instead of `compat` and `app:compat` (for example `app:tightbeam-e2e/<run-id>/`).

Needs: Linux x86_64 with glibc 2.39, bash, python3 3.12+, node 22+, npm, openssl, curl, ps, pgrep.
Network: the npm registry (the pi CLI, and the harness adapters the gateway installs on boot).

Output: `OUT/result.json`, one `COMPAT <operation> PASS|FAIL <detail>` line per check, `OUT/logs/`.
Exit 0 only if every operation passed; an operation that did not run counts against the result.
Without `--legacy-dir` the two pre-0.2 message rows are `not_run`.
