def directory(roles, workers):
    return [{"role": role, "worker": workers.get(role)} for role in roles]
