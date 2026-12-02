"""Return a native PreInvocation result. A failed identity never permits a model call."""
import hashlib
import json
import os
from pathlib import Path
import shlex
import signal
import sys

GROUP = "tightbeam-identity"
TERMINATE = {
    "terminationBehavior": "terminate",
    "injectSteps": [{"errorMessage": {"userMessage": "Tightbeam identity is unavailable."}}],
}


def definition(python, cwd, identity, digest):
    command = shlex.join([python, "-I", str(Path(__file__).absolute()), "invoke", cwd, identity, digest])
    return {"PreInvocation": [{"type": "command", "command": command, "timeout": 8}]}


def launch_ready(python, cwd, identity, digest):
    if not all(Path(path).is_absolute() for path in (python, cwd, identity)):
        return False
    if not os.access(python, os.X_OK):
        return False
    hooks = Path(cwd) / ".agents" / "hooks.json"
    return (
        json.loads(hooks.read_text(encoding="utf-8")).get(GROUP) == definition(python, cwd, identity, digest)
        and bool(identity_text(identity, digest))
    )


def identity_text(identity, digest):
    raw = Path(identity).read_bytes()
    if hashlib.sha256(raw).hexdigest() != digest:
        return None
    text = raw.decode("utf-8")
    return text if text.strip() else None


def timeout(_sig, _frame):
    raise TimeoutError("Identity lookup timed out.")


def invoke(cwd, identity, digest):
    signal.signal(signal.SIGALRM, timeout)
    signal.setitimer(signal.ITIMER_REAL, 2)
    try:
        request = json.load(sys.stdin)
        if request.get("hookEventName") != "PreInvocation" or Path(request["cwd"]).resolve() != Path(cwd).resolve():
            return TERMINATE
        guidance = identity_text(identity, digest)
        if not guidance:
            return TERMINATE
        return {"injectSteps": [{"systemMessage": {"systemMessage": guidance}}]}
    except Exception:
        return TERMINATE
    finally:
        signal.setitimer(signal.ITIMER_REAL, 0)


if __name__ == "__main__":
    mode, *args = sys.argv[1:]
    if mode == "invoke":
        result = invoke(*args) if len(args) == 3 else TERMINATE
        print(json.dumps(result))
    elif mode == "definition":
        print(json.dumps({GROUP: definition(*args)}))
    elif mode == "check":
        signal.signal(signal.SIGALRM, timeout)
        signal.setitimer(signal.ITIMER_REAL, 2)
        try:
            sys.exit(0 if launch_ready(*args) else 1)
        except Exception:
            sys.exit(1)
    else:
        sys.exit(1)
