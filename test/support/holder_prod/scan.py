"""Check SQLite's actual row visits for captured HolderProd statements."""
import ctypes as c
import json
from pathlib import Path
import sqlite3
import sys

library, database, queries = sys.argv[1:]
sqlite = c.CDLL(library)
pointer = c.c_void_p
integer = c.c_int
text = c.c_char_p


def bind_api(name, *arguments):
    fn = getattr(sqlite, "sqlite3_" + name)
    fn.argtypes = arguments
    return fn


open_db = bind_api("open_v2", text, c.POINTER(pointer), integer, text)
prepare = bind_api("prepare_v2", pointer, text, integer, c.POINTER(pointer), pointer)
step = bind_api("step", pointer)
finalize = bind_api("finalize", pointer)
close = bind_api("close", pointer)
bind_null = bind_api("bind_null", pointer, integer)
bind_int = bind_api("bind_int64", pointer, integer, c.c_int64)
bind_text = bind_api("bind_text", pointer, integer, text, integer, pointer)
scan = bind_api("stmt_scanstatus_v2", pointer, integer, integer, integer, pointer)
errmsg = bind_api("errmsg", pointer)
errmsg.restype = text

db = pointer()
assert open_db(database.encode(), c.byref(db), 1, None) == 0

with sqlite3.connect(Path(database).as_uri() + "?mode=ro", uri=True) as meta:
    base_tables = ("wakes", "turns", "assignments", "assignment_holder_prod_attempts")
    names = dict(meta.execute(
        "SELECT name, tbl_name FROM sqlite_master "
        "WHERE type IN ('table','index')"
    ))

for sql, params in json.loads(Path(queries).read_text()):
    statement = pointer()
    assert prepare(db, sql.encode(), -1, c.byref(statement), None) == 0, errmsg(db)

    for index, value in enumerate(params, 1):
        if value is None:
            assert bind_null(statement, index) == 0
        elif isinstance(value, int):
            assert bind_int(statement, index, value) == 0
        else:
            encoded = value.encode()
            assert bind_text(statement, index, encoded, len(encoded), pointer(-1)) == 0

    while (result := step(statement)) == 100:
        pass
    assert result == 101, errmsg(db)

    visits = dict.fromkeys(base_tables, 0)
    seeks = set()
    index = 0
    while True:
        # SQLITE_SCANSTAT_NVISIT, NAME, and EXPLAIN respectively.
        count = c.c_int64()
        if scan(statement, index, 1, 0, c.byref(count)):
            break
        name, detail = text(), text()
        assert scan(statement, index, 3, 0, c.byref(name)) == 0
        assert scan(statement, index, 4, 0, c.byref(detail)) == 0
        relation = (name.value or b"").decode()
        plan = (detail.value or b"").decode()
        if relation in names:
            assert plan.startswith("SEARCH "), (relation, count.value, plan)
            if names[relation] in visits:
                visits[names[relation]] += max(0, count.value)
            seeks.add(relation)
            print(f"{count.value:6}  {plan}")
        index += 1

    print("Base row visits:", visits)
    if sql.startswith("WITH assignment_starts"):
        assert {
            "holder_prod_own_wake", "holder_prod_quiet_wake", "holder_prod_pending_wake"
        } <= seeks, seeks

    assert visits["wakes"] < 2_000, visits
    assert visits["turns"] < 2_000, visits
    assert finalize(statement) == 0

assert close(db) == 0
