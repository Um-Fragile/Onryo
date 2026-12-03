"""
Onryo – database helpers.
Single SQLite file; this module is the only place that opens connections.
"""

import os
import sqlite3
from contextlib import contextmanager
from pathlib import Path

DB_PATH = os.environ.get("ONRYO_DB", "/opt/onryo/onryo.db")
SCHEMA_PATH = Path(__file__).with_name("schema.sql")


def init_db(path: str = DB_PATH) -> None:
    """Create tables from schema.sql if they don't exist (idempotent)."""
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with sqlite3.connect(path) as con:
        con.executescript(SCHEMA_PATH.read_text())
        con.commit()


@contextmanager
def get_db(path: str = DB_PATH):
    """Yield a connected sqlite3 connection with row_factory set."""
    con = sqlite3.connect(path)
    con.row_factory = sqlite3.Row
    con.execute("PRAGMA journal_mode=WAL;")
    con.execute("PRAGMA foreign_keys=ON;")
    try:
        yield con
        con.commit()
    except Exception:
        con.rollback()
        raise
    finally:
        con.close()


def log_event(event_type: str, message: str, service_id: int | None = None, db=None) -> None:
    """Append one row to the activity_log table.

    Pass an existing connection via *db* when calling from inside an open
    get_db() transaction: SQLite allows only one writer, so opening a second
    connection while the caller still holds an uncommitted write deadlocks
    with "database is locked". Reusing the caller's connection keeps the
    whole operation on a single transaction.
    """
    sql = "INSERT INTO activity_log (event_type, service_id, message) VALUES (?,?,?)"
    params = (event_type, service_id, message)
    if db is not None:
        db.execute(sql, params)
        return
    with get_db() as conn:
        conn.execute(sql, params)
