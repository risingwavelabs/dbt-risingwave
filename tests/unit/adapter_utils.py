"""Helpers that run our real connection manager against a MockServer."""

import multiprocessing
from contextlib import contextmanager
from types import ModuleType, SimpleNamespace
from typing import Any
from unittest.mock import patch

from dbt.adapters.contracts.connection import Connection, ConnectionState
from dbt.adapters.postgres.connections import PostgresConnectionManager
from mock_postgres import MockServer


def connection_manager(
    connections: ModuleType, server: MockServer, **profile: Any
) -> tuple[PostgresConnectionManager, Connection]:
    credentials = connections.RisingWaveCredentials.from_dict(
        {
            "host": "127.0.0.1",
            "user": "root",
            "password": "",
            "port": 4566,
            "dbname": "dev",
            "schema": "public",
            **profile,
        }
    )
    manager = connections.RisingWaveConnectionManager(
        SimpleNamespace(credentials=credentials), multiprocessing.get_context("spawn")
    )
    connection = connections.Connection(
        type="risingwave",
        name="model.project.my_model",
        credentials=credentials,
        state=ConnectionState.OPEN,
        handle=server.connect(),
    )

    manager.set_thread_connection(connection)

    return manager, connection


@contextmanager
def instant_waits(connections, on_wait=None):
    """Skips the wait before each retry."""

    def wait(cancelled, delay):
        if on_wait is not None:
            on_wait()

        return cancelled.is_set()

    with patch.object(connections, "_wait_before_retry", wait):
        yield
