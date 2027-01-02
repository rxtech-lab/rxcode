"""Summarize completed RxCodeMobile Bonjour TCP and WebSocket connections from log show --style ndjson."""

import json
import re
import sys
from collections import Counter
from pathlib import Path


def summarize(lines):
    upgrades = set()
    sockets = {}
    for line in lines:
        if not line.lstrip().startswith("{"):
            continue
        record = json.loads(line)
        if Path(record.get("processImagePath", "RxCodeMobile")).name != "RxCodeMobile":
            continue
        message = record.get("eventMessage", "")
        pid = record.get("processID")
        if pid is None:
            continue
        # A WebSocket upgrade summary can be logged after the TCP close.
        if record.get("subsystem") == "com.apple.CFNetwork":
            upgrade = re.search(r"\bresponse_status=101,\s*connection=(\d+)\b", message)
            if upgrade:
                upgrades.add((pid, upgrade[1]))
        if record.get("subsystem") != "com.apple.network" or record.get("category") != "connection":
            continue
        connection = re.search(r"\[C(\d+)(?=\s|\])", message)
        counts = re.search(r"bytes in/out:\s*(\d+)/(\d+)", message)
        if not connection or not counts or "Duration:" not in message:
            continue
        # The same connection counter can be printed more than once.
        key = pid, connection[1]
        old_in, old_out, direct = sockets.get(key, (0, 0, False))
        sockets[key] = (max(old_in, int(counts[1])), max(old_out, int(counts[2])),
                        direct or ("Bonjour @" in message and "TCP" in message))

    totals = {"bonjour_tcp": Counter(), "websocket": Counter(), "combined": Counter()}
    for key, (received, sent, direct) in sockets.items():
        if not direct and key not in upgrades:
            continue
        for label in ("bonjour_tcp" if direct else "websocket", "combined"):
            totals[label].update(connections=1, received=received, sent=sent, bytes=received + sent)
    return {"completed": totals, "upgrades_without_close": len(upgrades.difference(sockets))}


if __name__ == "__main__":
    print(json.dumps(summarize(sys.stdin), indent=2))
