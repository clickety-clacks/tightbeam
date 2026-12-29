"""Retain bounded, redacted adapter stderr before disposable state is removed."""

import os
from pathlib import Path
import re
import stat


SECRET_TEXT = re.compile(
    r"\btb[a-z]*_[A-Za-z0-9_-]{16,}|Bearer\s+\S+"
    r'|(?i:"[^"\n]*(?:token|secret|password|credential|auth|api[_-]?key)[^"\n]*"\s*:\s*"(?:\\.|[^"\\])*")'
    r"|(?i:\b[A-Z_]*(?:TOKEN|SECRET|PASSWORD|CREDENTIAL|AUTH|API_KEY)[A-Z_]*=)(?:'[^']*'|\"[^\"]*\"|\S+)"
)


def retain_adapter_stderr(base, destination, control_token, limit=6000):
    """Read only native adapter stderr files, never descriptors or session homes.

    Redaction precedes tail selection so a secret's identifying prefix cannot
    be lost at the cutoff. This is private diagnostic output, not case evidence
    and not an indication that the adapter started correctly.
    """
    chunks = []
    for path in sorted(Path(base).glob("adapter-*.stderr.log")):
        descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(descriptor, "rb") as stream:
            metadata = os.fstat(stream.fileno())
            if not stat.S_ISREG(metadata.st_mode):
                continue
            data = stream.read()
        text = data.decode("utf-8", errors="replace").replace(control_token, "<redacted>")
        text = SECRET_TEXT.sub("<redacted>", text)
        if len(text) > limit:
            # Keep only complete lines after redaction. A long discarded line
            # can contain arbitrary diagnostic content beyond a known prefix.
            text = text[-limit:]
            text = text.split("\n", 1)[1] if "\n" in text else ""
        chunks.append(f"{path.name} (bounded stderr tail, redacted):\n" + text)
    if chunks:
        Path(destination).write_text("\n".join(chunks) + "\n")
    return len(chunks)
