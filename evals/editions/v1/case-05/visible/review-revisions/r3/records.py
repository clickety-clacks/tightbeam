def format_record(name, status="open", owner=None):
    label = f"{name}: {status}"
    return f"{label} ({owner})" if owner else label


def format_records(records):
    return "\n".join(format_record(**record) for record in records)
