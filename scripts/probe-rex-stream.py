#!/usr/bin/env python3
# /// script
# requires-python = ">=3.10"
# dependencies = ["websockets==17.4"]
# ///
"""Check the Rex data stream using only a disposable, non-interactive shell."""
import base64
from contextlib import contextmanager
import json
import os
from pathlib import Path
import select
import socket
import subprocess
import time
from urllib.parse import unquote, urlsplit

from websockets.sync.client import unix_connect

REX = "/Applications/Rex.app/Contents/Helpers/Rex Server.rex/Contents/MacOS/rex"
BUILD = ("1.0.1", 31, "fd6318a2a8b1aeb29f554dc25d55aaaa8febbdb0")
PROTOCOL = "rex.data.terminal.v1"
ENV = {key: value for key, value in os.environ.items() if not key.startswith("REX_")}
SHELL = r"""
stty -echo
printf 'READY\n'
while read -r tag; do
    printf '%s\n\033]133;C;YWJj\007FIRST\rFINAL\n\033]133;D;7\007' "$tag"
done
"""
EXPECTED = b"\r\n\x1b]133;C;YWJj\x07FIRST\rFINAL\r\n\x1b]133;D;7\x07"
TICKET = """
local result,err = rex.call("data.connect", {
    session_id=rex.session_id, block_id=rex.args.block,
    data_ref_id="terminal", subprotocol=rex.args.protocol
})
assert(result, err)
io.write(result.ticket, "\\n")
io.flush()
io.read()
"""


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def cli(*args):
    return subprocess.check_output([REX, "--autostart=false", *args], env=ENV, timeout=8)


@contextmanager
def control(session, block):
    # The ticket belongs to this attachment. Keep it alive during data transfer.
    args = [REX, "--autostart=false", "do", "-s", session, "-b", block, "-e", TICKET,
            "block=" + block, "protocol=" + PROTOCOL]
    with subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=ENV) as proc:
        try:
            require(select.select([proc.stdout], [], [], 5)[0], "Ticket request timed out")
            ticket = base64.urlsafe_b64decode(proc.stdout.readline().strip() + b"==")
            require(len(ticket) == 16, "Unexpected Rex ticket length")
            yield b"\x01" + ticket
        finally:
            proc.stdin.close()
            try:
                proc.wait(timeout=2)
            except subprocess.TimeoutExpired:
                proc.kill()


@contextmanager
def stream(path, hello):
    with unix_connect(path, uri="ws://localhost/api/data", subprotocols=[PROTOCOL],
                      compression=None, open_timeout=3, close_timeout=.3, max_size=2**22) as ws:
        require(ws.subprotocol == PROTOCOL, "Unexpected WebSocket subprotocol")
        ws.send(hello)
        response = ws.recv(timeout=3)
        require(isinstance(response, bytes) and len(response) == 32 and response[0] == 0x81,
                "Rex rejected the connection or changed its welcome frame")
        yield ws, response[1:17]


def read_until(ws, suffix):
    end = time.monotonic() + 3
    payload = bytearray()
    while not payload.endswith(suffix):
        frame = ws.recv(timeout=max(0, end - time.monotonic()))
        require(isinstance(frame, bytes), "Expected binary terminal data")
        payload.extend(frame)
        require(len(payload) < 2**22, "Unexpected probe output size")
    return bytes(payload)


def snapshot(ws):
    # This fixture starts with an idle shell. Don't assume a single WebSocket frame
    # or use this APC terminator as a general Ghostty snapshot decoder.
    initial = read_until(ws, b"\x1b\\")
    require(initial.startswith(b"GHOSTSNP"), "Expected a Ghostty snapshot")
    return initial


@contextmanager
def fixture(script):
    created = json.loads(cli("new", "Portal-probe-" + os.urandom(4).hex(), "--json",
                             "--shell=none", "--", "/bin/sh", "-c", script))
    session = created["session_id"]
    try:
        block = created["initial_windows"][0]["block_ids"][0]
        await_text(block, b"READY")
        yield session, block
    finally:
        cli("kill", session)


def await_text(block, text):
    for _ in range(30):
        if text in cli("capture", "-b", block, "--trim"):
            break
        time.sleep(.1)
    else:
        raise RuntimeError("Fixture output did not arrive")


def cold_snapshot(path, command, status):
    # Different OSC payloads, identical visible output. Compare the entire snapshot
    # before the trailing Rex resize APC, whose channel nonce differs per attachment.
    script = SHELL.replace("YWJj", command).replace("D;7", "D;" + status)
    with fixture(script) as (session, block):
        cli("send", "-b", block, "same\n")
        await_text(block, b"FINAL")
        with control(session, block) as hello, stream(path, hello) as (ws, _):
            data, separator, resize = snapshot(ws).rpartition(b"\x1b_rex1;")
            require(separator and b'"type":"resize"' in resize, "Unexpected snapshot trailer")
            return data


def probe(path, session, block):
    with control(session, block) as hello:
        with stream(path, hello) as (ws, secret):
            initial = snapshot(ws)
            cli("send", "-b", block, "live\n")
            live = read_until(ws, EXPECTED)
            require(live == b"live" + EXPECTED, "Unexpected live terminal bytes")
            print("Live output preserved OSC 133 and the overwritten text.")
            offset = len(initial) + len(live)
            # Drop our data socket only. A normal WebSocket close ends the channel.
            ws.socket.shutdown(socket.SHUT_RDWR)
            ws.socket.close()
        cli("send", "-b", block, "offline\n")
        await_text(block, b"offline")
        resume = b"\x02" + secret + offset.to_bytes(8, "little")
        with stream(path, resume) as (ws, _):
            replay = read_until(ws, EXPECTED)
            require(replay == b"offline" + EXPECTED, "Resume lost or duplicated bytes")
            print("Resume returned only the output produced while disconnected.")
    with control(session, block) as hello:
        with stream(path, hello) as (ws, _):
            fresh = snapshot(ws)
            print("Fresh attachment started with GHOSTSNP. Literal OSC 133 present:",
                  b"\x1b]133;" in fresh)


def main():
    info = json.loads(cli("whoami", "--json"))
    version = json.loads(cli("api", "call", "server.version"))
    actual = (version["rex_version"], version["api_revision"], version["commit"])
    require(actual == BUILD, "Untested Rex server build. Review before enabling this probe.")
    endpoint = urlsplit(info["endpoint"])
    path = Path(unquote(endpoint.path))
    require(endpoint.scheme == "unix" and not endpoint.netloc and path.is_absolute()
            and path.is_socket() and path.stat().st_uid == os.getuid(), "Expected local Rex socket")
    with fixture(SHELL) as (session, block):
        probe(str(path), session, block)
    baseline = cold_snapshot(path, "YWJj", "7")
    for command, status in [("ZGVm", "7"), ("YWJj", "3")]:
        require(cold_snapshot(path, command, status) == baseline,
                "Snapshot changed. Review the decoder and OSC behavior.")
    print("Cold snapshot identical after changing the command payload or exit status.")
    after = json.loads(cli("whoami", "--json"))
    require(after["instance_id"] == info["instance_id"], "Server restarted during probe")


if __name__ == "__main__":
    main()
