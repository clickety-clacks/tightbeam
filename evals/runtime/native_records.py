"""Record shapes from the pinned 0.1.18 native command handlers.

The CLI removes the HTTP result envelope. Assignment creation has both flat
and accepted-in-transaction wrapped paths; assignment-get and work-item-create
return records directly. Attest returns an assignment/attest pair.
"""


class NativeRecordError(RuntimeError):
    pass


def command_record(value, command, expected=None):
    shapes = {
        "work-item-create": (None, "wi_", ("ownerUserId", "title")),
        "assign": ("assignment", "asg_", ("holderKey", "workItemId", "subject")),
        "dispatch": ("assignment", "asg_", ("holderKey", "workItemId", "subject")),
        "assignment-get": (None, "asg_", ("holderKey", "workItemId", "subject")),
        "attest": ("attest", "att_", ("assignmentId", "kind", "bySession")),
    }
    wrapper, prefix, fields = shapes[command]
    record = value
    if isinstance(value, dict) and wrapper in value:
        record = value[wrapper]
    elif command == "attest":
        record = None
    if (not isinstance(record, dict) or not isinstance(record.get("id"), str)
            or not record["id"].startswith(prefix) or not set(fields) <= record.keys()
            or any(record.get(key) != wanted for key, wanted in (expected or {}).items())):
        # Never include response values: they may contain private authored text.
        keys = sorted(value) if isinstance(value, dict) else []
        nested = sorted(record) if isinstance(record, dict) and record is not value else []
        raise NativeRecordError(f"native_record_mismatch:{command}:keys={keys}:record_keys={nested}")
    return record
