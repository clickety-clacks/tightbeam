def format_record(name, status="open", owner=None):
    label = f"{name}: {status}"
    return f"{label} ({owner})" if owner else label
