"""A mock psycopg2 connection for unit tests.

Tests script how the server replies to each statement.
"""

from collections.abc import Sequence
from dataclasses import dataclass
from typing import Any

import psycopg2
import psycopg2.errors


def pg_error(sqlstate: str, message: str) -> psycopg2.Error:
    base = psycopg2.errors.lookup(sqlstate)
    # `pgcode` is read-only on psycopg2 errors, so a subclass overrides it.
    error_type = type(base.__name__, (base,), {"pgcode": sqlstate})

    return error_type(message)


Row = tuple[Any, ...]


@dataclass
class Result:
    columns: Sequence[str] = ()
    rows: Sequence[Row] = ()


Reply = Result | psycopg2.Error


def ok(rows: Sequence[Row] = (), columns: Sequence[str] = ()) -> Reply:
    return Result(columns=columns, rows=rows)


def fail(sqlstate: str, message: str) -> Reply:
    return pg_error(sqlstate, message)


class MockServer:
    """A scripted database server for unit tests.
    `on` matches statements by prefix and uses its replies once each, in order.
    Any other statement succeeds with no rows.
    """

    def __init__(self, backend_pid: int = 1):
        self.backend_pid = backend_pid
        self.executed: list[str] = []
        self._replies: dict[str, list[Reply]] = {}

    def on(self, sql_prefix: str, *replies: Reply) -> None:
        self._replies.setdefault(sql_prefix.upper(), []).extend(replies)

    def connect(self) -> "MockHandle":
        return MockHandle(self)

    def _reply_to(self, sql: str) -> Reply:
        statement = sql.lstrip().upper()

        for prefix, replies in self._replies.items():
            if statement.startswith(prefix) and replies:
                return replies.pop(0)

        return ok()


class MockHandle:
    def __init__(self, server: MockServer):
        self._server = server

    def cursor(self) -> "MockCursor":
        return MockCursor(self._server)

    def get_backend_pid(self) -> int:
        return self._server.backend_pid


class MockCursor:
    def __init__(self, server: MockServer):
        self._server = server
        self._result = Result()

    def execute(self, sql: str, bindings: Any = None) -> None:
        self._server.executed.append(sql)
        reply = self._server._reply_to(sql)

        if isinstance(reply, psycopg2.Error):
            raise reply

        self._result = reply

    @property
    def description(self) -> list[Row] | None:
        return [(name,) for name in self._result.columns] or None

    @property
    def statusmessage(self) -> str:
        return "OK"

    @property
    def rowcount(self) -> int:
        return len(self._result.rows)

    def fetchall(self) -> list[Row]:
        return list(self._result.rows)
