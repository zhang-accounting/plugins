#!/usr/bin/env python3
"""End-to-end integration test suite and performance benchmark for the balance-after plugin.

Runs against a real `zhang` binary via `zhang serve` (HTTP BQL + built-in queries) and `zhang lsp` (stdio LSP).

Usage:
    ZHANG_BIN=/path/to/zhang python3 plugins/balance-after/tests/run_e2e.py
    python3 plugins/balance-after/tests/run_e2e.py --zhang-bin /path/to/zhang
"""

import argparse
import datetime
import json
import os
import pathlib
import select
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request


PLUGIN_DIR = pathlib.Path(__file__).resolve().parent.parent
PLUGIN_LUA = PLUGIN_DIR / "balance_after.lua"
FIXTURES_DIR = pathlib.Path(__file__).resolve().parent / "fixtures"


def pick_free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def http_json(url: str, payload=None, timeout: float = 10.0):
    data = None
    headers = {}
    if payload is not None:
        data = json.dumps(payload).encode("utf-8")
        headers["Content-Type"] = "application/json"
    req = urllib.request.Request(url, data=data, headers=headers)
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return json.loads(resp.read().decode("utf-8"))


def metas_to_dict(metas):
    if isinstance(metas, dict):
        return metas
    out = {}
    if isinstance(metas, list):
        for item in metas:
            if isinstance(item, dict) and "key" in item:
                out[item["key"]] = item.get("value")
    return out


class ZhangServer:
    def __init__(self, zhang_bin: str, ledger_dir: pathlib.Path, entry: str):
        self.zhang_bin = zhang_bin
        self.ledger_dir = ledger_dir
        self.entry = entry
        self.port = pick_free_port()
        self.base_url = f"http://127.0.0.1:{self.port}"
        self.proc = None
        self.startup_ms = 0.0

    def __enter__(self):
        cmd = [
            self.zhang_bin,
            "serve",
            str(self.ledger_dir),
            "-e",
            self.entry,
            "--addr",
            "127.0.0.1",
            "-p",
            str(self.port),
            "--no-report",
            "--plugins",
            "read",
        ]
        t0 = time.monotonic()
        self.proc = subprocess.Popen(
            cmd,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        deadline = t0 + 30.0
        last_err = None
        while time.monotonic() < deadline:
            if self.proc.poll() is not None:
                out, err = self.proc.communicate(timeout=5)
                raise RuntimeError(
                    f"zhang serve exited early (rc={self.proc.returncode})\nstdout:\n{out}\nstderr:\n{err}"
                )
            try:
                http_json(f"{self.base_url}/api/info", timeout=1.0)
                self.startup_ms = (time.monotonic() - t0) * 1000.0
                return self
            except Exception as exc:
                last_err = exc
                time.sleep(0.05)
        self.stop()
        raise RuntimeError(f"zhang serve did not become ready within 30s: {last_err}")

    def stop(self):
        if self.proc and self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait(timeout=5)

    def __exit__(self, exc_type, exc, tb):
        self.stop()

    def query(self, bql: str):
        resp = http_json(f"{self.base_url}/api/query", {"query": bql})
        data = resp.get("data", resp)
        cols = [c["name"] for c in data["columns"]]
        return [dict(zip(cols, row)) for row in data["rows"]]

    def builtin_query(self, name: str, params: dict):
        resp = http_json(f"{self.base_url}/api/query/builtins/{name}", {"params": params})
        data = resp.get("data", resp)
        cols = [c["name"] for c in data["columns"]]
        return [dict(zip(cols, row)) for row in data["rows"]]


def setup_ledger_from_fixture(fixture_name: str, entry_name: str = None) -> tuple[pathlib.Path, str]:
    src = FIXTURES_DIR / fixture_name
    assert src.exists(), f"Missing fixture: {src}"
    entry = entry_name or ("main.bean" if src.suffix == ".bean" else "main.zhang")
    tmpdir = pathlib.Path(tempfile.mkdtemp(prefix="zhang-ba-e2e-"))
    plugins_dir = tmpdir / "plugins"
    plugins_dir.mkdir(parents=True, exist_ok=True)
    shutil.copy2(PLUGIN_LUA, plugins_dir / "balance_after.lua")
    shutil.copy2(src, tmpdir / entry)
    return tmpdir, entry


def fetch_state(srv: ZhangServer):
    checks = srv.query("SELECT * FROM #balance_after_checks")
    errors = srv.query("SELECT kind, message, file, line, metas FROM #errors")
    builtin_errors = srv.builtin_query("journals.errors", {"size": 200, "offset": 0})
    for err in errors:
        err["metas_dict"] = metas_to_dict(err["metas"])
    for err in builtin_errors:
        err["metas_dict"] = metas_to_dict(err["metas"])
    return checks, errors, builtin_errors


def assert_no_plugin_failure(errors):
    failures = [e for e in errors if e["kind"] == "PluginAnalysisFailed"]
    assert not failures, f"Unexpected PluginAnalysisFailed: {failures}"


# ---- LSP stdio helper -------------------------------------------------------------------------------------------


def lsp_send(proc, payload: dict):
    body = json.dumps(payload).encode("utf-8")
    header = f"Content-Length: {len(body)}\r\n\r\n".encode("ascii")
    proc.stdin.write(header + body)
    proc.stdin.flush()


def lsp_read_bytes(fd, n: int, deadline: float) -> bytes:
    buf = bytearray()
    while len(buf) < n:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise TimeoutError("Timed out reading LSP bytes")
        ready, _, _ = select.select([fd], [], [], remaining)
        if not ready:
            raise TimeoutError("Timed out waiting for LSP output")
        chunk = os.read(fd, n - len(buf))
        if not chunk:
            raise EOFError("LSP stdout closed unexpectedly")
        buf.extend(chunk)
    return bytes(buf)


def lsp_read(proc, deadline: float):
    # Read headers directly from raw fd so Python's BufferedReader never hides bytes from select().
    fd = proc.stdout.fileno()
    header_buf = bytearray()
    while not header_buf.endswith(b"\r\n\r\n"):
        header_buf.extend(lsp_read_bytes(fd, 1, deadline))
    headers = {}
    for line in header_buf[:-4].decode("ascii").split("\r\n"):
        k, _, v = line.partition(":")
        headers[k.strip().lower()] = v.strip()
    length = int(headers["content-length"])
    body = lsp_read_bytes(fd, length, deadline)
    return json.loads(body.decode("utf-8"))


def run_lsp_diagnostics(
    zhang_bin: str,
    ledger_dir: pathlib.Path,
    entry: str,
    expect_substring: str = None,
) -> list[dict]:
    entry_path = (ledger_dir / entry).resolve()
    root_uri = ledger_dir.resolve().as_uri()
    entry_uri = entry_path.as_uri()
    text = entry_path.read_text(encoding="utf-8")

    proc = subprocess.Popen(
        [zhang_bin, "lsp", "--root", str(ledger_dir), "--entry", entry, "--plugins", "read"],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        bufsize=0,
    )
    try:
        lsp_send(
            proc,
            {
                "jsonrpc": "2.0",
                "id": 1,
                "method": "initialize",
                "params": {
                    "processId": os.getpid(),
                    "rootUri": root_uri,
                    "capabilities": {},
                },
            },
        )
        deadline = time.monotonic() + 15.0
        init_ok = False
        collected = None
        while time.monotonic() < deadline:
            msg = lsp_read(proc, deadline)
            if msg.get("id") == 1:
                init_ok = True
                break
        assert init_ok, "LSP initialize did not receive response"

        lsp_send(proc, {"jsonrpc": "2.0", "method": "initialized", "params": {}})
        lsp_send(
            proc,
            {
                "jsonrpc": "2.0",
                "method": "textDocument/didOpen",
                "params": {
                    "textDocument": {
                        "uri": entry_uri,
                        "languageId": "zhang",
                        "version": 1,
                        "text": text,
                    }
                },
            },
        )

        # Wait for publishDiagnostics for entry_uri. Foreground syntax diagnostics arrive first,
        # followed by debounced background semantic diagnostics from the loaded ledger + analyzers.
        deadline = time.monotonic() + 10.0
        settle_deadline = None
        while time.monotonic() < deadline:
            read_until = min(deadline, settle_deadline) if settle_deadline else deadline
            try:
                msg = lsp_read(proc, read_until)
            except TimeoutError:
                if settle_deadline is not None:
                    break
                raise
            if msg.get("method") == "textDocument/publishDiagnostics":
                params = msg.get("params", {})
                if params.get("uri") == entry_uri:
                    diags = params.get("diagnostics", [])
                    collected = diags
                    if expect_substring:
                        if any(expect_substring in (d.get("message") or "") for d in diags):
                            break
                    else:
                        # Give the background semantic loader time to publish if any error exists.
                        settle_deadline = time.monotonic() + 1.0

        lsp_send(proc, {"jsonrpc": "2.0", "id": 2, "method": "shutdown", "params": None})
        shutdown_deadline = time.monotonic() + 5.0
        while time.monotonic() < shutdown_deadline:
            msg = lsp_read(proc, shutdown_deadline)
            if msg.get("id") == 2:
                break
        lsp_send(proc, {"jsonrpc": "2.0", "method": "exit", "params": None})
        rc = proc.wait(timeout=5)
        assert rc == 0, f"zhang lsp exited with rc={rc}"
        assert collected is not None, "Did not receive publishDiagnostics from zhang lsp"
        return collected
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait(timeout=5)


# ---- 12 Test Scenarios ------------------------------------------------------------------------------------------


def test_01_same_day_timed(zhang_bin: str):
    d, entry = setup_ledger_from_fixture("01_same_day_timed.zhang")
    try:
        with ZhangServer(zhang_bin, d, entry) as srv:
            checks, errors, builtin_errors = fetch_state(srv)
            assert_no_plugin_failure(errors)
            assert len(errors) == 0, f"Expected 0 errors, got {errors}"
            assert len(builtin_errors) == 0, f"Expected 0 builtin errors, got {builtin_errors}"
            assert len(checks) == 4
            assert all(c["status"] == "ok" for c in checks)
            assert [c["actual"] for c in checks] == ["3000", "2790", "2210", "2000"]
            assert checks[1]["prev_match_date"] == "2026-12-01"
            assert checks[2]["prev_match_date"] == "2026-12-24"
        diags = run_lsp_diagnostics(zhang_bin, d, entry)
        assert len(diags) == 0, f"Expected 0 LSP diagnostics for clean ledger, got {diags}"
    finally:
        shutil.rmtree(d, ignore_errors=True)


def test_02_same_day_dateless(zhang_bin: str):
    d, entry = setup_ledger_from_fixture("02_same_day_dateless.zhang")
    try:
        with ZhangServer(zhang_bin, d, entry) as srv:
            checks, errors, _ = fetch_state(srv)
            assert_no_plugin_failure(errors)
            assert len(errors) == 0, f"Expected 0 errors, got {errors}"
            assert len(checks) == 4
            assert all(c["status"] == "ok" for c in checks)
            assert [c["time"] for c in checks] == ["00:00:00"] * 4
            assert [c["actual"] for c in checks] == ["2500", "2320", "2000", "1820"]
    finally:
        shutil.rmtree(d, ignore_errors=True)


def test_03_same_minute(zhang_bin: str):
    d, entry = setup_ledger_from_fixture("03_same_minute.zhang")
    try:
        with ZhangServer(zhang_bin, d, entry) as srv:
            checks, errors, _ = fetch_state(srv)
            assert_no_plugin_failure(errors)
            assert len(errors) == 0, f"Expected 0 errors, got {errors}"
            assert len(checks) == 4
            assert all(c["status"] == "ok" for c in checks)
            assert [c["actual"] for c in checks] == ["2000", "1870", "1720", "1500"]
    finally:
        shutil.rmtree(d, ignore_errors=True)


def test_04_dateless_topup_swap(zhang_bin: str):
    d, entry = setup_ledger_from_fixture("04_dateless_topup_swap.zhang")
    try:
        with ZhangServer(zhang_bin, d, entry) as srv:
            checks, errors, builtin_errors = fetch_state(srv)
            assert_no_plugin_failure(errors)
            assert len(checks) == 3
            assert [c["status"] for c in checks] == ["ok", "diverged", "diverged"]
            assert [c["difference"] for c in checks] == ["0", "210", "1000"]

            plugin_errs = [e for e in errors if e["kind"] == "PluginError"]
            assert len(plugin_errs) == 2, f"Expected 2 mismatch errors, got {plugin_errs}"
            assert len(builtin_errors) == 2

            # Both diagnostics must emit full same-day order-swap hints naming the other transaction and exact direction.
            msgs = [e["metas_dict"]["message"] for e in plugin_errs]
            assert any(
                'moving same-day transaction "JR East | Morning ride" (08:30:00, -210 JPY) before this transaction would reconcile'
                in m
                for m in msgs
            ), f"Missing full 'before' swap hint: {msgs}"
            assert any(
                'moving same-day transaction "Station Kiosk | Suica top-up" (00:00:00, +1000 JPY) after this transaction would reconcile'
                in m
                for m in msgs
            ), f"Missing full 'after' swap hint: {msgs}"
    finally:
        shutil.rmtree(d, ignore_errors=True)


def test_05_missing_txn_first_and_all_and_lsp(zhang_bin: str):
    # 5a: default report="first" + LSP diagnostic check
    d1, entry1 = setup_ledger_from_fixture("05_missing_txn_first.zhang")
    try:
        with ZhangServer(zhang_bin, d1, entry1) as srv:
            checks, errors, builtin_errors = fetch_state(srv)
            assert_no_plugin_failure(errors)
            assert len(checks) == 5
            assert [c["status"] for c in checks] == ["ok", "ok", "diverged", "carried", "carried"]
            assert [c["difference"] for c in checks] == ["0", "0", "210", "210", "210"]
            assert checks[2]["prev_match_date"] == "2026-12-21"
            assert checks[2]["prev_match_file"] is not None

            plugin_errs = [e for e in errors if e["kind"] == "PluginError"]
            assert len(plugin_errs) == 1, f"Expected 1 error under report=first, got {plugin_errs}"
            assert len(builtin_errors) == 1
            m = plugin_errs[0]["metas_dict"]
            assert m["plugin"] == "balance-after"
            assert m["kind"] == "BalanceAfterMismatch"
            assert m["account"] == "Assets:Transit:Suica"
            assert m["commodity"] == "JPY"
            assert m["expected"] == "2290"
            assert m["actual"] == "2500"
            assert m["difference"] == "210"
            assert m["status"] == "diverged"
            assert m["prev_match_date"] == "2026-12-21"
            assert "2026-12-21" in m["message"]
            assert "210 JPY over" in m["message"]
            assert "txn_id" in m  # auto-populated by Zhang for txn-targeted diagnostics
            assert "account_name" not in m

        # Verify real `zhang lsp` publishes the BalanceAfterMismatch diagnostic on the exact line!
        diags = run_lsp_diagnostics(zhang_bin, d1, entry1, expect_substring="balance-after")
        ba_diags = [dg for dg in diags if "balance-after" in (dg.get("message") or "")]
        assert len(ba_diags) == 1, f"Expected 1 balance-after LSP diagnostic, got {diags}"
        assert "2500 JPY" in ba_diags[0]["message"] and "2290 JPY" in ba_diags[0]["message"]
        # Line of `2026-12-22 12:00:00 * "Konbini" "Lunch"` (1-based line 22 -> 0-based line 21)
        assert ba_diags[0]["range"]["start"]["line"] == 21, f"Unexpected LSP range: {ba_diags[0]['range']}"
    finally:
        shutil.rmtree(d1, ignore_errors=True)

    # 5b: report="all"
    d2, entry2 = setup_ledger_from_fixture("05_missing_txn_all.zhang")
    try:
        with ZhangServer(zhang_bin, d2, entry2) as srv:
            checks, errors, _ = fetch_state(srv)
            assert_no_plugin_failure(errors)
            assert len(checks) == 5
            assert [c["status"] for c in checks] == ["ok", "ok", "diverged", "carried", "carried"]
            plugin_errs = [e for e in errors if e["kind"] == "PluginError"]
            assert len(plugin_errs) == 3, f"Expected 3 errors under report=all, got {plugin_errs}"
            statuses = [e["metas_dict"]["status"] for e in plugin_errs]
            assert statuses == ["diverged", "carried", "carried"]
    finally:
        shutil.rmtree(d2, ignore_errors=True)


def test_06_single_point_typo(zhang_bin: str):
    d, entry = setup_ledger_from_fixture("06_single_point_typo.zhang")
    try:
        with ZhangServer(zhang_bin, d, entry) as srv:
            checks, errors, _ = fetch_state(srv)
            assert_no_plugin_failure(errors)
            assert len(checks) == 3
            assert [c["status"] for c in checks] == ["ok", "diverged", "ok"]
            plugin_errs = [e for e in errors if e["kind"] == "PluginError"]
            assert len(plugin_errs) == 1
            msg = plugin_errs[0]["metas_dict"]["message"]
            assert "typo or receipt OCR error" in msg, f"Missing typo/OCR hint in message: {msg}"
            assert "2026-12-22" in msg
    finally:
        shutil.rmtree(d, ignore_errors=True)


def test_07_multi_currency_and_formats(zhang_bin: str):
    d, entry = setup_ledger_from_fixture("07_multi_currency_and_formats.zhang")
    try:
        with ZhangServer(zhang_bin, d, entry) as srv:
            checks, errors, _ = fetch_state(srv)
            assert_no_plugin_failure(errors)
            assert len(checks) == 6
            assert all(c["status"] == "ok" for c in checks), f"Expected all valid checks ok, got {checks}"
            commodities = [c["commodity"] for c in checks]
            assert commodities == ["USD", "JPY", "USD", "USD", "JPY", "JPY"]
            assert checks[3]["actual"] == "1234.20"
            assert checks[4]["actual"] == "-500"
            assert checks[5]["actual"] == "0"

            invalid_errs = [
                e for e in errors if e["kind"] == "PluginError" and e["metas_dict"].get("kind") == "BalanceAfterInvalid"
            ]
            assert len(invalid_errs) == 2, f"Expected 2 BalanceAfterInvalid errors, got {errors}"
    finally:
        shutil.rmtree(d, ignore_errors=True)


def test_08_multi_posting_same_account(zhang_bin: str):
    d, entry = setup_ledger_from_fixture("08_multi_posting_same_account.zhang")
    try:
        with ZhangServer(zhang_bin, d, entry) as srv:
            checks, errors, _ = fetch_state(srv)
            assert_no_plugin_failure(errors)
            assert len(errors) == 0, f"Expected 0 errors, got {errors}"
            assert len(checks) == 3
            assert all(c["status"] == "ok" for c in checks)
            assert [c["actual"] for c in checks] == ["2000", "1800", "1600"]
    finally:
        shutil.rmtree(d, ignore_errors=True)


def test_09_pad_recovery(zhang_bin: str):
    d, entry = setup_ledger_from_fixture("09_pad_recovery.zhang")
    try:
        with ZhangServer(zhang_bin, d, entry) as srv:
            checks, errors, _ = fetch_state(srv)
            assert_no_plugin_failure(errors)
            assert len(checks) == 6
            suica = [c for c in checks if c["account"] == "Assets:Transit:Suica"]
            pasmo = [c for c in checks if c["account"] == "Assets:Transit:PASMO"]
            assert [c["status"] for c in suica] == ["ok", "diverged", "ok"]
            assert [c["status"] for c in pasmo] == ["ok", "diverged", "ok"]
            assert suica[2]["actual"] == "550"
            assert pasmo[2]["actual"] == "650"
            plugin_errs = [e for e in errors if e["kind"] == "PluginError"]
            assert len(plugin_errs) == 2
            # M4: pad-reconciled gaps must not be misdiagnosed as single-point receipt typos/OCR errors.
            for err in plugin_errs:
                msg = err["metas_dict"]["message"]
                assert "typo or receipt OCR error" not in msg, f"Pad recovery emitted false typo/OCR hint: {msg}"
    finally:
        shutil.rmtree(d, ignore_errors=True)


def test_10_beancount_dialect(zhang_bin: str):
    d, entry = setup_ledger_from_fixture("10_beancount_dialect.bean", entry_name="main.bean")
    try:
        with ZhangServer(zhang_bin, d, entry) as srv:
            checks, errors, _ = fetch_state(srv)
            assert_no_plugin_failure(errors)
            assert len(checks) == 3
            assert [c["status"] for c in checks] == ["ok", "ok", "diverged"]
            assert checks[2]["actual"] == "1590"
            assert checks[2]["expected"] == "1490"
            assert checks[2]["difference"] == "100"
            plugin_errs = [e for e in errors if e["kind"] == "PluginError"]
            assert len(plugin_errs) == 1
            assert plugin_errs[0]["metas_dict"]["kind"] == "BalanceAfterMismatch"
    finally:
        shutil.rmtree(d, ignore_errors=True)


def test_11_custom_meta_key(zhang_bin: str):
    d, entry = setup_ledger_from_fixture("11_custom_meta_key.zhang")
    try:
        with ZhangServer(zhang_bin, d, entry) as srv:
            checks, errors, _ = fetch_state(srv)
            assert_no_plugin_failure(errors)
            assert len(checks) == 3
            assert [c["status"] for c in checks] == ["ok", "ok", "diverged"]
            assert checks[0]["expected"] == "2000"  # ignored balance_after: "999999 JPY"
            plugin_errs = [e for e in errors if e["kind"] == "PluginError"]
            assert len(plugin_errs) == 1
            assert "receipt_balance" in plugin_errs[0]["metas_dict"]["message"]
    finally:
        shutil.rmtree(d, ignore_errors=True)


def test_12_anti_example_missing_commute(zhang_bin: str):
    d, entry = setup_ledger_from_fixture("12_anti_example_missing_commute.zhang")
    try:
        with ZhangServer(zhang_bin, d, entry) as srv:
            checks, errors, _ = fetch_state(srv)
            assert_no_plugin_failure(errors)
            assert len(checks) == 6
            suica = [c for c in checks if c["account"] == "Assets:Transit:Suica"]
            pasmo = [c for c in checks if c["account"] == "Assets:Transit:PASMO"]
            assert [c["status"] for c in suica] == ["ok", "diverged", "carried"]
            assert [c["status"] for c in pasmo] == ["ok", "diverged", "carried"]
            plugin_errs = [e for e in errors if e["kind"] == "PluginError"]
            assert len(plugin_errs) == 2, f"Expected 2 diverged errors, got {plugin_errs}"
            for err in plugin_errs:
                msg = err["metas_dict"]["message"]
                assert "moving same-day transaction" not in msg, f"False same-day swap hint on missing commute: {msg}"
                assert "would reconcile" not in msg, f"False reconcile hint on missing commute: {msg}"
    finally:
        shutil.rmtree(d, ignore_errors=True)


def test_13_anti_example_duplicate_txn(zhang_bin: str):
    d, entry = setup_ledger_from_fixture("13_anti_example_duplicate_txn.zhang")
    try:
        with ZhangServer(zhang_bin, d, entry) as srv:
            checks, errors, _ = fetch_state(srv)
            assert_no_plugin_failure(errors)
            assert len(checks) == 3
            assert [c["status"] for c in checks] == ["ok", "ok", "diverged"]
            assert checks[2]["difference"] == "-210"
            plugin_errs = [e for e in errors if e["kind"] == "PluginError"]
            assert len(plugin_errs) == 1, f"Expected 1 diverged error on duplicate txn, got {plugin_errs}"
            msg = plugin_errs[0]["metas_dict"]["message"]
            assert "moving same-day transaction" not in msg, f"False same-day swap hint on duplicate txn: {msg}"
            assert "would reconcile" not in msg, f"False reconcile hint on duplicate txn: {msg}"
    finally:
        shutil.rmtree(d, ignore_errors=True)


def test_14_benchmark_5000_txns(zhang_bin: str):
    tmpdir = pathlib.Path(tempfile.mkdtemp(prefix="zhang-ba-bench-"))
    try:
        plugins_dir = tmpdir / "plugins"
        plugins_dir.mkdir(parents=True, exist_ok=True)
        shutil.copy2(PLUGIN_LUA, plugins_dir / "balance_after.lua")

        lines = [
            'option "features.plugin" "true"',
            'option "operating_currency" "JPY"',
            'plugin "plugins/balance_after.lua"',
            "",
            "2020-01-01 00:00:00 open Assets:Transit:Suica JPY",
            "2020-01-01 00:00:00 open Expenses:Transport:Train JPY",
            "2020-01-01 00:00:00 open Equity:Opening JPY",
            "",
            '2020-01-01 00:00:00 * "Opening"',
            "  Assets:Transit:Suica 2000000 JPY",
            "  Equity:Opening",
            "",
        ]
        balance = 2000000
        start_dt = datetime.datetime(2020, 1, 2, 8, 0, 0)
        total_txns = 5000
        checkpoint_every = 10  # 500 checkpoints

        for i in range(1, total_txns + 1):
            dt = start_dt + datetime.timedelta(minutes=i * 30)
            amount = -((i % 5 + 1) * 100)
            balance += amount
            lines.append(f'{dt.strftime("%Y-%m-%d %H:%M:%S")} * "Transit" "Trip {i}"')
            lines.append(f"  Assets:Transit:Suica {amount} JPY")
            if i % checkpoint_every == 0:
                lines.append(f'    balance_after: "{balance} JPY"')
            lines.append("  Expenses:Transport:Train")
            lines.append("")

        (tmpdir / "main.zhang").write_text("\n".join(lines), encoding="utf-8")

        with ZhangServer(zhang_bin, tmpdir, "main.zhang") as srv:
            t_q0 = time.monotonic()
            checks, errors, _ = fetch_state(srv)
            query_ms = (time.monotonic() - t_q0) * 1000.0
            assert_no_plugin_failure(errors)
            assert len(errors) == 0, f"Expected 0 errors in 5000-txn benchmark, got {len(errors)}: {errors[:3]}"
            assert len(checks) == 500, f"Expected 500 checkpoints, got {len(checks)}"
            assert all(c["status"] == "ok" for c in checks)
            assert checks[-1]["actual"] == str(balance)
            return {
                "txns": total_txns,
                "checkpoints": len(checks),
                "startup_and_analysis_ms": round(srv.startup_ms, 1),
                "query_ms": round(query_ms, 1),
            }
    finally:
        shutil.rmtree(tmpdir, ignore_errors=True)


def main():
    parser = argparse.ArgumentParser(description="Run balance-after E2E tests against a real zhang binary.")
    parser.add_argument("--zhang-bin", default=os.environ.get("ZHANG_BIN", "zhang"), help="Path to zhang binary")
    parser.add_argument("--skip-bench", action="store_true", help="Skip the 5,000-transaction benchmark")
    args = parser.parse_args()

    tests = [
        ("01_same_day_timed (+LSP clean)", test_01_same_day_timed),
        ("02_same_day_dateless", test_02_same_day_dateless),
        ("03_same_minute", test_03_same_minute),
        ("04_dateless_topup_swap", test_04_dateless_topup_swap),
        ("05_missing_txn_first_all (+LSP diag)", test_05_missing_txn_first_and_all_and_lsp),
        ("06_single_point_typo", test_06_single_point_typo),
        ("07_multi_currency_and_formats", test_07_multi_currency_and_formats),
        ("08_multi_posting_same_account", test_08_multi_posting_same_account),
        ("09_pad_recovery", test_09_pad_recovery),
        ("10_beancount_dialect", test_10_beancount_dialect),
        ("11_custom_meta_key", test_11_custom_meta_key),
        ("12_anti_example_missing_commute", test_12_anti_example_missing_commute),
        ("13_anti_example_duplicate_txn", test_13_anti_example_duplicate_txn),
    ]
    if not args.skip_bench:
        tests.append(("14_benchmark_5000_txns", test_14_benchmark_5000_txns))

    bench_result = None
    failed = 0
    for name, fn in tests:
        t0 = time.monotonic()
        try:
            res = fn(args.zhang_bin)
            elapsed_ms = (time.monotonic() - t0) * 1000.0
            if name == "14_benchmark_5000_txns":
                bench_result = res
            print(f"[PASS] {name} ({elapsed_ms:.1f} ms)")
        except Exception as exc:
            failed += 1
            elapsed_ms = (time.monotonic() - t0) * 1000.0
            print(f"[FAIL] {name} ({elapsed_ms:.1f} ms): {exc}", file=sys.stderr)

    print(f"\nSummary: {len(tests) - failed}/{len(tests)} passed")
    if bench_result:
        print(
            f"Benchmark: {bench_result['txns']} txns, {bench_result['checkpoints']} checkpoints, "
            f"startup+analysis={bench_result['startup_and_analysis_ms']} ms, "
            f"query={bench_result['query_ms']} ms"
        )
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
