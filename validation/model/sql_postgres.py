"""Independent PostgreSQL witness using a disposable, Unix-socket-only cluster."""

from contextlib import contextmanager
import hashlib
import itertools
import os
from pathlib import Path
import pwd
import re
import resource
import shutil
import signal
import subprocess
import tempfile
import time


LOG_LIMIT = 16 * 1024 * 1024
PORT = "5432"  # Only names the socket inside our private directory.
COPY_ESCAPE = re.compile(r"\\(.)?")
COPY_CHAR = {"\\": "\\", "b": "\b", "f": "\f", "n": "\n", "r": "\r", "t": "\t", "v": "\v"}
INTEGER = re.compile(r"-?(?:0|[1-9][0-9]*)")


def _file_limit():
    soft, _ = resource.getrlimit(resource.RLIMIT_FSIZE)
    return LOG_LIMIT if soft == resource.RLIM_INFINITY else min(LOG_LIMIT, soft)


def _limit_files():
    limit = _file_limit()
    resource.setrlimit(resource.RLIMIT_FSIZE, (limit, limit))


def _spawn(command, directory, env, stdout, stderr):
    return subprocess.Popen(command, cwd=directory, env=env, stdin=subprocess.DEVNULL,
                            stdout=stdout, stderr=stderr, start_new_session=True, preexec_fn=_limit_files)


def _wait(command, directory, env, stdout, stderr, timeout):
    process = _spawn(command, directory, env, stdout, stderr)
    try:
        return process.wait(timeout=timeout)
    except subprocess.TimeoutExpired as error:
        raise TimeoutError(f"PostgreSQL {command[0]} timed out; evidence: {directory}") from error
    finally:
        if process.returncode is None:
            try:
                os.killpg(process.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass  # Already exited; still reap the direct child.
            process.wait(timeout=2)


def _check_size(path):
    if path.stat().st_size >= _file_limit():
        raise ValueError(f"PostgreSQL output reached the file limit: {path}")


def _run(command, directory, label, env, timeout):
    out = directory / f"{label}.stdout"
    err = directory / f"{label}.stderr"
    with out.open("xb") as stdout, err.open("xb") as stderr:
        status = _wait(command, directory, env, stdout, stderr, timeout)
    if status != 0:
        raise ValueError(f"PostgreSQL {command[0]} exited {status}; evidence: {err}")
    for path in (out, err):
        _check_size(path)
    return out


def _binaries(evidence, env, timeout):
    initdb = shutil.which("initdb")
    if initdb is None:
        raise FileNotFoundError("PostgreSQL initdb must be on PATH")
    # initdb itself invokes the sibling postgres, not the postgres on PATH.
    bindir = Path(initdb).resolve().parent
    tools = {}
    for name in ("initdb", "postgres", "psql", "pg_isready"):
        path = (bindir / name).resolve(strict=True)
        output = _run([path, "--version"], evidence, f"version-{name}", env, timeout)
        prefix = f"{name} (PostgreSQL) "
        version = output.read_text(encoding="utf-8").strip()
        if not version.startswith(prefix):
            raise ValueError(f"Unexpected PostgreSQL version output: {output}")
        with path.open("rb") as stream:
            digest = hashlib.file_digest(stream, "sha256").hexdigest()
        tools[name] = {"path": str(path), "version": version.removeprefix(prefix), "sha256": digest}
    if len({tool["version"] for tool in tools.values()}) != 1:
        raise ValueError(f"PostgreSQL binaries disagree on version; evidence: {evidence}")
    return tools


def _ready(server, probe, evidence, env, timeout):
    deadline = time.monotonic() + timeout
    out = evidence / "readiness.stdout"
    err = evidence / "readiness.stderr"
    with out.open("xb") as stdout, err.open("xb") as stderr:
        while (remaining := deadline - time.monotonic()) > 0:
            if server.poll() is not None:
                raise ValueError(f"PostgreSQL exited {server.returncode} before startup; evidence: {evidence}")
            status = _wait(probe, evidence, env, stdout, stderr, remaining)
            if status == 0:
                break
            if status not in (1, 2):
                raise ValueError(f"PostgreSQL readiness probe exited {status}; evidence: {err}")
            time.sleep(min(0.05, max(0, deadline - time.monotonic())))
        else:
            raise TimeoutError(f"PostgreSQL did not become ready; evidence: {evidence}")
    for path in (out, err):
        _check_size(path)


def _stop(server, evidence, timeout):
    if server.poll() is not None:
        return
    try:
        # Fast shutdown disconnects clients and rolls back open transactions.
        server.send_signal(signal.SIGINT)
        status = server.wait(timeout=min(timeout, 5))
        if status != 0:
            raise ValueError(f"PostgreSQL shutdown exited {status}; evidence: {evidence}")
    except subprocess.TimeoutExpired as error:
        # On immediate shutdown PostgreSQL itself kills nonresponsive backends
        # after five seconds. Backends have their own process groups.
        server.send_signal(signal.SIGQUIT)
        server.wait(timeout=7)
        raise TimeoutError(f"PostgreSQL fast shutdown timed out; evidence: {evidence}") from error
    finally:
        if server.poll() is None:
            server.kill()
            server.wait(timeout=2)


def _copy(query, name):
    # Let the query's own top-level ORDER BY govern COPY's row stream; no
    # subquery aggregation, client sorting, or dialect-specific label parsing.
    # https://www.postgresql.org/docs/18/sql-copy.html
    return f"\\o {name}\nCOPY (\n{query}\n) TO STDOUT WITH (FORMAT text);\n\\o\n"


def _value(field, kind):
    if field == r"\N":
        return None
    if kind == "TEXT":
        return COPY_ESCAPE.sub(lambda match: COPY_CHAR[match[1]], field)
    if kind == "BOOLEAN" and field in ("t", "f"):
        return field == "t"
    # PostgreSQL widens SUM(bigint) to numeric; accept only canonical integers
    # in the signed 64-bit intersection, with no casting or rounding in SQL.
    if kind == "BIGINT" and INTEGER.fullmatch(field):
        value = int(field)
        if -(1 << 63) <= value < (1 << 63):
            return value
    raise ValueError(f"PostgreSQL result left the exact {kind} subset")


def _rows(path, kinds):
    _check_size(path)
    rows = []
    with path.open(encoding="utf-8", newline="\n") as stream:
        for number, line in enumerate(stream, 1):
            fields = line.removesuffix("\n").split("\t")
            if not line.endswith("\n") or len(fields) != len(kinds):
                raise ValueError(f"Invalid PostgreSQL COPY record at {path}:{number}")
            try:
                rows.append([_value(field, kind) for field, kind in zip(fields, kinds)])
            except (KeyError, ValueError) as error:
                raise ValueError(f"Invalid PostgreSQL COPY value at {path}:{number}: {error}") from error
    return rows


class _PostgresOracle:
    def __init__(self, tools, connection, env, evidence, timeout):
        self._env = env
        self._timeout = timeout
        self._replay_ids = itertools.count()
        self._psql = [tools["psql"]["path"], "-Xqw", "-v", "ON_ERROR_STOP=1", *connection, "-f", "input.sql"]
        profile = """SELECT current_setting('server_version'), version(),
       current_setting('server_encoding'), current_setting('client_encoding'),
       datcollate, datctype, datlocprovider, current_setting('listen_addresses'),
       current_setting('unix_socket_directories'), inet_server_addr() IS NULL
FROM pg_database WHERE datname = current_database()"""
        rows, = self._execute(evidence, "", [(profile, ["TEXT"] * 9 + ["BOOLEAN"])], "")
        version = tools["postgres"]["version"]
        socket = connection[1]
        if len(rows) != 1 or rows[0][0] != version or rows[0][2:] != ["UTF8", "UTF8", "C", "C", "c", "", socket, True]:
            raise ValueError(f"Unexpected PostgreSQL server identity or settings; evidence: {evidence}")
        self.identity = {"version": version, "server_version": rows[0][1], "binaries": tools,
                         "server_encoding": "UTF8", "client_encoding": "UTF8", "collation": "C", "ctype": "C",
                         "locale_provider": "libc", "transport": "private Unix socket only; peer authentication",
                         "isolation": "fresh template0 database per replay",
                         "marshal": "ordered COPY TO STDOUT (text); integral numeric checked as signed i64"}

    def _execute(self, directory, setup, queries, teardown):
        copies = [f"query-{index:03d}.copy" for index in range(len(queries))]
        script = directory / "input.sql"
        with script.open("x", encoding="utf-8", newline="\n") as stream:
            stream.write(setup)
            for (query, _), name in zip(queries, copies):
                stream.write(_copy(query, name))
            stream.write(teardown)
        _run(self._psql, directory, "psql", self._env, self._timeout)
        return [_rows(directory / name, kinds) for (_, kinds), name in zip(queries, copies)]

    def query(self, directory, setup, queries):
        directory = directory / "postgres"
        directory.mkdir()
        database = f"replay_{next(self._replay_ids)}"
        prelude = f"CREATE DATABASE {database} TEMPLATE template0;\n\\connect {database}\n"
        teardown = f"\\connect postgres\nDROP DATABASE {database};\n"
        return self._execute(directory, prelude + "".join(f"{statement};\n" for statement in setup), queries, teardown)


@contextmanager
def postgres_oracle(evidence, timeout):
    """Run PostgreSQL as the current non-root account, without external settings."""
    if os.geteuid() == 0:
        raise ValueError("The PostgreSQL witness must run as a non-root user")
    user = pwd.getpwuid(os.geteuid()).pw_name
    evidence = evidence / "postgres"
    evidence.mkdir()
    # Linux Unix socket paths are short; neither TMPDIR nor the evidence path
    # controls this private (0700) directory. No PG*, psqlrc or user home leaks in.
    with tempfile.TemporaryDirectory(prefix="goossql-pg-", dir="/tmp") as scratch:
        env = {"PATH": os.defpath, "HOME": scratch, "TMPDIR": scratch, "LC_ALL": "C", "TZ": "UTC",
               "PGCLIENTENCODING": "UTF8"}
        tools = _binaries(evidence, env, timeout)
        data = Path(scratch) / "data"
        connection = ["-h", scratch, "-p", PORT, "-U", user, "-d", "postgres"]
        _run([tools["initdb"]["path"], "-D", data, "--username", user, "--auth-local=peer", "--auth-host=reject",
              "--locale-provider=libc", "--locale=C", "--encoding=UTF8", "--wal-segsize=1", "--no-instructions"],
             evidence, "initdb", env, timeout)
        command = [tools["postgres"]["path"], "-D", data, "-p", PORT,
                   "-c", "listen_addresses=", "-c", f"unix_socket_directories={scratch}",
                   "-c", "unix_socket_permissions=0700", "-c", "logging_collector=off",
                   "-c", f"statement_timeout={int(timeout * 1000)}"]
        out = evidence / "server.stdout"
        err = evidence / "server.stderr"
        with out.open("xb") as stdout, err.open("xb") as stderr:
            server = _spawn(command, evidence, env, stdout, stderr)
            try:
                _ready(server, [tools["pg_isready"]["path"], *connection, "-t", "1"], evidence, env, timeout)
                yield _PostgresOracle(tools, connection, env, evidence, timeout)
                if server.poll() is not None:
                    raise ValueError(f"PostgreSQL exited {server.returncode} during replay; evidence: {err}")
            finally:
                _stop(server, evidence, timeout)
                for path in (out, err):
                    _check_size(path)
