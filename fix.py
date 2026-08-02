#!/usr/bin/env python3
"""Find a Devialet Phantom pair on the LAN and recover it from the "no audio after
pairing" fault by restarting both speakers WITHOUT splitting the pair.

    ./fix.py                 # discover, diagnose, confirm, restart, wait
    ./fix.py -y              # no confirmation prompt
    ./fix.py --dry-run       # diagnose only, change nothing
    ./fix.py --hosts 192.168.1.10,192.168.1.11

Why this exists: forming a stereo pair (or switching source on one) zeroes the
volume and drops the group's current source. Splitting the pair does NOT undo it
and actively makes things worse -- it discards the state a restart needs. Restarting
with the pair intact is the recovery.

Important: this script cannot verify that sound is audible. The IP Control API
reports playingState "playing" whether or not anything reaches the drivers.

Self-contained: Python 3 standard library only.
"""

from __future__ import annotations

import argparse
import json
import re
import shutil
import socket
import subprocess
import sys
import time
import urllib.error
import urllib.request

SERVICE = "_devialet-http._tcp"
API = "/ipcontrol/v1"
AUDIO_LAG_HINT = 240   # seconds; ~4 min observed from restart to both speakers audible
BROWSE_SECS = 6.0


# --------------------------------------------------------------------------- HTTP

class ApiError(RuntimeError):
    pass


def api(host: str, path: str, method: str = "GET", body=None, timeout: float = 5.0):
    """Call the IP Control API. Returns parsed JSON, or {} for an empty body.

    Speakers return HTTP 200 even for logical errors, encoding them as
    {"error": {"code": ...}} -- see err_code().
    """
    data = None
    headers = {"Accept": "application/json"}
    if method in ("POST", "PUT", "PATCH"):
        data = json.dumps(body if body is not None else {}).encode()
        headers["Content-Type"] = "application/json"
    req = urllib.request.Request(f"http://{host}{API}{path}", data=data,
                                 headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = resp.read().decode("utf-8", "replace").strip()
    except urllib.error.HTTPError as e:
        raw = e.read().decode("utf-8", "replace").strip()
    except (urllib.error.URLError, socket.timeout, OSError) as e:
        raise ApiError(f"{host}: {method} {path}: {e}") from e
    if not raw:
        return {}
    try:
        return json.loads(raw)
    except json.JSONDecodeError:
        return {}


def err_code(resp):
    if isinstance(resp, dict) and isinstance(resp.get("error"), dict):
        return resp["error"].get("code") or "UnknownError"
    return None


# ---------------------------------------------------------------------- discovery

def _run(cmd: list[str], seconds: float) -> str:
    """Run a never-exiting browse command for `seconds`, then return its output."""
    try:
        p = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    except (FileNotFoundError, PermissionError):
        return ""
    try:
        out, _ = p.communicate(timeout=seconds)
    except subprocess.TimeoutExpired:
        p.kill()
        out, _ = p.communicate()
    return out or ""


def resolve(hostname: str):
    """Resolve a hostname to IPv4.

    A Homebrew/python.org CPython does NOT resolve *.local through mDNSResponder,
    so getaddrinfo() fails on the speakers' .local names even though the rest of
    macOS resolves them fine. Ask dns-sd directly first.
    """
    h = hostname.rstrip(".")
    if h.endswith(".local"):
        if shutil.which("dns-sd"):
            m = re.search(r"\bAdd\b.*?\s(\d+\.\d+\.\d+\.\d+)\s", _run(["dns-sd", "-G", "v4", h], 3.0))
            if m:
                return m.group(1)
        if shutil.which("avahi-resolve"):
            m = re.search(r"(\d+\.\d+\.\d+\.\d+)", _run(["avahi-resolve", "-4", "-n", h], 3.0))
            if m:
                return m.group(1)
    try:
        return socket.getaddrinfo(h, None, socket.AF_INET)[0][4][0]
    except OSError:
        return None


def _scan_local_24() -> list[str]:
    """Last resort: probe the local /24 for the IP Control API."""
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.connect(("192.0.2.1", 1))          # TEST-NET-1, no traffic actually sent
        local = s.getsockname()[0]
        s.close()
    except OSError:
        return []
    prefix = local.rsplit(".", 1)[0]
    print(f"  mDNS found nothing; scanning {prefix}.0/24 ...")
    found = []
    for i in range(1, 255):
        ip = f"{prefix}.{i}"
        try:
            with socket.create_connection((ip, 80), timeout=0.25):
                pass
        except OSError:
            continue
        try:
            if api(ip, "/devices/current", timeout=2.0).get("deviceId"):
                found.append(ip)
        except ApiError:
            pass
    return found


def discover() -> list[str]:
    """Return IPv4 addresses of Devialet speakers on the LAN."""
    hosts = []
    if shutil.which("dns-sd"):
        browse = _run(["dns-sd", "-B", SERVICE, "local."], BROWSE_SECS)
        instances = []
        for line in browse.splitlines():
            if SERVICE + "." in line and " Add " in line:
                name = line.split(SERVICE + ".", 1)[1].strip()
                if name and name not in instances:
                    instances.append(name)
        for inst in instances:
            res = _run(["dns-sd", "-L", inst, SERVICE, "local."], 3.0)
            m = re.search(r"can be reached at\s+(\S+?):(\d+)", res)
            if m:
                ip = resolve(m.group(1))
                if ip and ip not in hosts:
                    hosts.append(ip)
    if not hosts and shutil.which("avahi-browse"):
        out = _run(["avahi-browse", "-rptk", SERVICE], BROWSE_SECS)
        for line in out.splitlines():
            f = line.split(";")
            if len(f) > 7 and f[0] == "=" and re.match(r"^\d+\.\d+\.\d+\.\d+$", f[7]):
                if f[7] not in hosts:
                    hosts.append(f[7])
    if not hosts:
        hosts = _scan_local_24()
    return hosts


# ----------------------------------------------------------------------- helpers

def banner(msg: str) -> None:
    print(f"\n{'=' * 72}\n{msg}\n{'=' * 72}")


def gather(hosts: list[str]) -> list[dict]:
    out = []
    for h in hosts:
        try:
            dev = api(h, "/devices/current", timeout=4.0)
        except ApiError as e:
            print(f"  {h:<16} UNREACHABLE ({e})")
            continue
        try:
            sysinfo = api(h, "/systems/current", timeout=4.0)
        except ApiError:
            sysinfo = {}
        out.append({"host": h, "dev": dev, "sys": sysinfo})
    return out


def describe(info: list[dict]) -> tuple[bool, bool]:
    """Print state. Returns (is_paired, fault_present)."""
    for i in info:
        d, s = i["dev"], i["sys"]
        print(f"  {d.get('serial', '?'):<16} {i['host']:<16} "
              f"{d.get('role', '?'):<11} "
              f"{'LEADER  ' if d.get('isSystemLeader') else 'follower'} "
              f"fw {(d.get('release') or {}).get('version', '?'):<8} "
              f"system={s.get('systemType', '?')}/{len(s.get('devices', []))}")

    system_ids = {i["sys"].get("systemId") for i in info if i["sys"]}
    paired = (len(info) > 1 and len(system_ids) == 1
              and any(i["sys"].get("systemType") == "stereo" for i in info))

    host = info[0]["host"]
    try:
        cur = api(host, "/groups/current/sources/current", timeout=4.0)
    except ApiError:
        cur = {}
    sid = ((cur or {}).get("source") or {}).get("sourceId")
    vol = api(host, "/groups/current/sources/current/soundControl/volume", timeout=4.0)
    volcode = err_code(vol)

    print()
    if sid:
        si = (cur or {}).get("streamInfo") or {}
        live = all(k in si for k in ("bitDepth", "channels", "samplingRate"))
        print(f"  current source : {(cur.get('source') or {}).get('type')} "
              f"({(cur or {}).get('playingState', '?')})")
        print(f"  volume         : {vol.get('volume') if not volcode else volcode}")
        print(f"  decoding a real stream: {'YES' if live else 'no'}"
              + (f"  [{si.get('samplingRate')}Hz {si.get('bitDepth')}bit {si.get('channels')}]"
                 if live else ""))
        fault = False
    else:
        print("  current source : *** NONE ***   <- fault signature present")
        print(f"  volume         : {volcode or vol.get('volume')}")
        fault = True

    print(f"  paired         : {'yes (stereo)' if paired else 'NO'}")
    return paired, fault


def wait_back(hosts: list[str], timeout: int = 300) -> bool:
    """Wait until every host answers, several times consecutively.

    A naive 'poll until reachable' returns instantly: speakers keep serving for a
    few seconds after accepting the restart. Require them to go down first, then
    demand consecutive successes.
    """
    deadline = time.time() + timeout
    streak = 0
    seen_down = False
    while time.time() < deadline:
        up = 0
        for h in hosts:
            try:
                api(h, "/devices/current", timeout=2.0)
                up += 1
            except ApiError:
                pass
        if up < len(hosts):
            seen_down = True
            streak = 0
        elif seen_down:
            streak += 1
        if streak >= 4:
            return True
        print(f"    {up}/{len(hosts)} up{'  (waiting for shutdown)' if not seen_down else ''}   ",
              end="\r", flush=True)
        time.sleep(3)
    return False


# -------------------------------------------------------------------------- main

def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("-y", "--yes", action="store_true", help="skip confirmation")
    ap.add_argument("--dry-run", action="store_true", help="diagnose only, change nothing")
    ap.add_argument("--hosts", default=None, help="comma-separated, skips discovery")
    ap.add_argument("--wait", type=int, default=AUDIO_LAG_HINT,
                    help=f"seconds to wait for audio onset (default {AUDIO_LAG_HINT})")
    args = ap.parse_args()
    sys.stdout.reconfigure(line_buffering=True)

    banner("1. FINDING SPEAKERS")
    if args.hosts:
        hosts = [h.strip() for h in args.hosts.split(",") if h.strip()]
    else:
        print("  browsing for Devialet speakers ...")
        hosts = discover()
    if not hosts:
        print("  none found. Are you on the same network as the speakers?")
        print("  Bypass discovery with: ./fix.py --hosts 192.168.1.10,192.168.1.11")
        return 1

    info = gather(hosts)
    if not info:
        print("  found, but nothing answered over HTTP.")
        return 1

    banner("2. CURRENT STATE")
    paired, fault = describe(info)

    if not paired:
        print("\n  NOTE: not currently a stereo pair. This recovery is for a PAIRED system.")
        print("  Create the pair in the Devialet app FIRST, then run this. Never split a")
        print("  pair to fix it -- that is what makes the fault unrecoverable.")
    if not fault:
        print("\n  NOTE: a source is already selected, so the usual fault signature is absent.")
        print("  If you still hear nothing, restart anyway -- the API cannot see whether")
        print("  audio is actually reaching the drivers.")

    if args.dry_run:
        print("\n  --dry-run: stopping here, nothing changed.")
        return 0

    banner("3. RESTART (pair left intact)")
    targets = [i["host"] for i in info]
    print("  will restart: " + ", ".join(f"{i['dev'].get('serial')}@{i['host']}" for i in info))
    if not args.yes:
        try:
            if input("  proceed? [Y/n] ").strip().lower() in ("n", "no"):
                print("  aborted.")
                return 1
        except (EOFError, KeyboardInterrupt):
            print("\n  aborted.")
            return 1

    for h in targets:
        try:
            api(h, "/devices/current/restart", method="POST", body={}, timeout=8.0)
            print(f"  restart sent -> {h}")
        except ApiError as e:
            print(f"  restart FAILED -> {h}: {e}")

    banner("4. WAITING FOR SPEAKERS TO COME BACK")
    if not wait_back(targets):
        print("\n  timed out. Check power/network and re-run.")
        return 1
    print("\n  all speakers back online")

    banner("5. WAITING FOR AUDIO")
    print("  Speakers rejoin in ~30s but AUDIO LAGS BY MINUTES, and the two sides start")
    print("  at different times -- one channel playing alone is normal here. The API")
    print("  cannot detect audio, so this is just a timer. Listen.\n")
    t0 = time.time()
    while time.time() - t0 < args.wait:
        try:
            cur = api(targets[0], "/groups/current/sources/current", timeout=3.0)
            src = (cur or {}).get("source") or {}
            si = (cur or {}).get("streamInfo") or {}
            live = all(k in si for k in ("bitDepth", "channels", "samplingRate"))
            state = (f"{src.get('type', 'NONE')} / {(cur or {}).get('playingState', '-')}"
                     f" / stream={'live' if live else 'idle'}")
        except ApiError:
            state = "unreachable"
        print(f"    +{int(time.time() - t0):>3}s  {state}          ", end="\r", flush=True)
        time.sleep(5)

    banner("6. DONE")
    describe(gather(targets))
    print("""
  Listen now. If both speakers are playing, you are done.
  If still silent, wait another couple of minutes -- the onset lag is long.

  To keep it working:
    - do NOT split the pair to troubleshoot; that makes it unrecoverable
    - do NOT switch source (casting Spotify to a working pair re-breaks it)
    - after any power interruption, expect to run this again
""")
    return 0


if __name__ == "__main__":
    sys.exit(main())
