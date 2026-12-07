#!/usr/bin/env python3
"""Regression suite for vpnhelper and vpnstore.

No root and no network: the ip and quick tools are stubbed, and every
temp file lives under a mkdtemp directory. Run: python3 helper-test.py
"""
import contextlib
import fcntl
import hashlib
import importlib.util
import io
import json
import os
import re
import stat
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

REPO = Path(os.environ.get("WGPVPN_REPO", Path(__file__).resolve().parent))


def load(name):
    from importlib.machinery import SourceFileLoader
    path = str(REPO / name)
    spec = importlib.util.spec_from_file_location(
        name, path, loader=SourceFileLoader(name, path))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


fails = []


def check(cond, label):
    if cond:
        print(f"PASS {label}")
    else:
        fails.append(label)
        print(f"FAIL {label}")


vpnh = load("vpnhelper")
store = load("vpnstore")

tmp = Path(tempfile.mkdtemp(prefix="wgpvpn-test-"))
vpnh.RUN_DIR = tmp / "run"

CFG = tmp / "sxott.conf"
CFG.write_bytes(
    b"[Interface]\nPrivateKey = k\nPostUp = echo hi # inline\n"
    b"Address = 10.0.0.2/24\n[Peer]\nPreUp = echo evil\n")
HASH = hashlib.sha256(CFG.read_bytes()).hexdigest()
vpns = {"vpns": [{"name": "sxott", "path": str(CFG), "routes": []}]}
vpns_path = tmp / "vpns.json"
vpns_path.write_text(json.dumps(vpns))

# Stub for /usr/bin/ip: never touch the live network stack.
ipstub = tmp / "ipstub"
ipstub.write_text("#!/bin/sh\nexit 0\n")
ipstub.chmod(0o755)
vpnh.IP = str(ipstub)

ok_quick = tmp / "awg-quick"
ok_quick.write_text("#!/bin/sh\nexit 0\n")
ok_quick.chmod(0o755)
fail_quick = tmp / "wg-quick"
fail_quick.write_text("#!/bin/sh\necho 'stub down failed' >&2\nexit 1\n")
fail_quick.chmod(0o755)
fd = os.open(os.devnull, os.O_RDONLY)

# 1 snapshot naming, content, mode
data, snap = vpnh.verified_config(str(CFG), HASH, "sxott")
check(snap == str(tmp / "run" / "sxott.conf"), "snapshot path is RUN_DIR/<name>.conf")
check(Path(snap).read_bytes() == CFG.read_bytes(), "snapshot content equals verified bytes")
check(stat.S_IMODE(os.stat(snap).st_mode) == 0o600, "snapshot mode 0600")
Path(snap).unlink()

# 2 EEXIST refuses, does not overwrite, and names the root remedy
Path(snap).write_bytes(b"stale")
try:
    vpnh.verified_config(str(CFG), HASH, "sxott")
    check(False, "EEXIST refuses")
except SystemExit as exc:
    check("already exists" in str(exc), "EEXIST refuses")
    check("as root" in str(exc), "EEXIST advice names root")
check(Path(snap).read_bytes() == b"stale", "EEXIST does not overwrite")
Path(snap).unlink()

# 3 name rule: helper limit, and the store must not be looser
check(vpnh.NAME_OK.match("a" * 15) is not None, "15-char name allowed")
check(vpnh.NAME_OK.match("a" * 16) is None, "16-char name refused")
check(store.NAME_OK.pattern == vpnh.NAME_OK.pattern,
      "store NAME_OK matches the helper rule")

# 4 hook_lines mirrors awg-quick parse_options
check(vpnh.hook_lines(CFG.read_bytes()) == ["PostUp = echo hi # inline"],
      "hook_lines: interface-scoped, unstripped value, peer hooks excluded")

# 5 with_hooks claims only when the child ran
no_claim = "hooks" not in vpnh.with_hooks("sxott is up", CFG.read_bytes(), False)
claim = vpnh.with_hooks("sxott is up", CFG.read_bytes(), True).endswith(
    "PostUp = echo hi # inline")
check(no_claim, "no hook claim when quick skipped")
check(claim, "hook claim when quick ran")

# 6 do_down: quick failure with link up mutates nothing
vpnh.link_state = lambda name: "up"
vpns["vpns"][0]["routes"] = [{"cidr": "10.1.0.0/16", "bypass": False}]
vpns_path.write_text(json.dumps(vpns))
vpnh.write_record("sxott", [("10.1.0.0/16", "eth0")])
rec = vpnh.record_path("sxott")
down_err = io.StringIO()
try:
    with contextlib.redirect_stderr(down_err):
        vpnh.do_down(str(fail_quick), str(vpns_path), "sxott", HASH, fd)
    check(False, "do_down exits when quick fails and link up")
except SystemExit:
    check(True, "do_down exits when quick fails and link up")
    check(rec.exists(), "do_down quick-failure keeps the record")
    check("PostUp = echo hi" in down_err.getvalue(),
          "do_down failure discloses hooks that may have run")
    check("failure: PostUp = echo hi" in down_err.getvalue(),
          "do_down disclosure is one line (survives status truncation)")
rec.unlink(missing_ok=True)

# 6b do_down: quick failure with link gone still discloses the hooks that
# may have run, and completes the cleanup
vpnh.link_state = lambda name: "down"
vpnh.write_record("sxott", [("10.1.0.0/16", "eth0")])
buf = io.StringIO()
with contextlib.redirect_stdout(buf):
    vpnh.do_down(str(fail_quick), str(vpns_path), "sxott", HASH, fd)
out = buf.getvalue()
check("sxott is down" in out, "do_down proceeds when quick fails and link gone")
check("hooks ran as root" in out, "do_down claims hooks when the child started")
check(not vpnh.record_path("sxott").exists(), "do_down link-gone removes the record")

# 7 do_up hook claim tracks whether quick ran
vpnh.link_state = lambda name: "up"
buf = io.StringIO()
with contextlib.redirect_stdout(buf):
    vpnh.do_up(str(ok_quick), str(vpns_path), "sxott", HASH, fd)
check("sxott is up" in buf.getvalue() and "hooks ran as root" not in buf.getvalue(),
      "do_up: no hook claim when quick skipped")
vpnh.link_state = lambda name: "down"
buf = io.StringIO()
with contextlib.redirect_stdout(buf):
    vpnh.do_up(str(ok_quick), str(vpns_path), "sxott", HASH, fd)
check("hooks ran as root" in buf.getvalue(),
      "do_up: hook claim when quick ran")

# 8 the installed quick tool's parse rule (skipped when absent)
awg_quick = Path("/usr/sbin/awg-quick")
if not awg_quick.is_file():
    print("SKIP installed awg-quick parse rule (binary not present)")
else:
    dummy = tmp / "wgpntest1.conf"
    mk = tmp / "wgpntest1.abcd1234"
    script = awg_quick.read_text()
    pl = next(l for l in script.splitlines()
              if "valid interface name" in l and "=~" in l)
    m = re.search(r"=~ (.*) \]\]", pl)
    check("valid interface name" in pl, "installed quick tool states the .conf rule")

    def parses(name):
        r = subprocess.run(
            ["bash", "-c",
             f'CONFIG_FILE="$1"; [[ $CONFIG_FILE =~ {m.group(1)} ]] && echo ok || echo die',
             "_", name], capture_output=True, text=True)
        return r.stdout.strip()

    check(parses(str(dummy)) == "ok", "awg-quick parse rule accepts <name>.conf")
    check(parses(str(mk)) == "die", "awg-quick parse rule rejects mkstemp name")

# 9 vpnstore reads each config once for hooks and hash
calls = []
orig = store.config_bytes


def counted(p):
    calls.append(p)
    return orig(p)


store.config_bytes = counted
store.with_tools({"vpns": [{"name": "sxott", "path": str(CFG), "routes": []}],
                  "tools": {}})
check(len(calls) == 1, "with_tools reads each config once")
store.config_bytes = orig

# 10 lowercase section header: awg-quick runs it (nocasematch), so both
# parsers must disclose it
lower_cfg = tmp / "lower.conf"
lower_cfg.write_bytes(b"[interface]\nPostUp = echo lower\n[Peer]\nPreUp = echo x\n")
check(vpnh.hook_lines(lower_cfg.read_bytes()) == ["PostUp = echo lower"],
      "hook_lines discloses lowercase [interface] hooks")
check(store.hooks_from(lower_cfg.read_bytes()) == ["PostUp = echo lower"],
      "hooks_from discloses lowercase [interface] hooks")

# 11 a break splitlines would cut stays one hook line, as bash keeps it
tricky = tmp / "tricky.conf"
tricky.write_bytes(b"[Interface]\nPostUp = echo a\x0becho b\n")
check(vpnh.hook_lines(tricky.read_bytes()) == ["PostUp = echo a\x0becho b"],
      "hook_lines keeps \\v inside one hook line")
check(store.hooks_from(tricky.read_bytes()) == ["PostUp = echo a\x0becho b"],
      "hooks_from keeps \\v inside one hook line")

# 12 SIGTERM terminates the running child politely, then unwinds
marker = tmp / "term-marker"
ready = tmp / "term-ready"
child_stub = tmp / "trap-quick"
# Races this stub must not have: a TERM before the trap is installed kills
# the shell by default; a trapped signal is deferred until a foreground
# command finishes; and a background job that inherits the stdout/stderr
# pipes keeps communicate() blocked after the shell exits. So: install the
# trap, announce readiness, then block in `wait` with the sleep's pipes
# closed.
child_stub.write_text(
    f'#!/bin/sh\ntrap \'echo got > {marker}; exit 0\' TERM\n'
    f'echo ready > {ready}\nsleep 30 >/dev/null 2>&1 &\nwait\n')
child_stub.chmod(0o755)
vpnh._current_child = None
runner = threading.Thread(target=vpnh.sh, args=([str(child_stub)],), daemon=True)
runner.start()
deadline = time.time() + 5
while not ready.exists() and time.time() < deadline:
    time.sleep(0.02)
check(ready.exists(), "child stub installed its trap")
deadline = time.time() + 5
while getattr(vpnh, "_current_child", None) is None and time.time() < deadline:
    time.sleep(0.02)
check(getattr(vpnh, "_current_child", None) is not None,
      "sh exposes the running child")
try:
    vpnh._on_term(15, None)
    check(False, "_on_term raises SystemExit")
except SystemExit as exc:
    check(exc.code == 143, "_on_term raises SystemExit 143")
deadline = time.time() + 5
while not marker.exists() and time.time() < deadline:
    time.sleep(0.02)
check(marker.exists(), "SIGTERM handler lets the child trap run")
runner.join(timeout=5)
check(getattr(vpnh, "_current_child", None) is None,
      "child handle cleared after the run")
try:
    vpnh._on_term(15, None)
    check(False, "_on_term with no child still raises SystemExit")
except SystemExit:
    check(True, "_on_term with no child still raises SystemExit")

# 13 approve-hooks binds to the displayed hash
store_path = tmp / "vpns-store.json"
store_path.write_text(json.dumps(vpns))
store.VPNS_PATH = store_path


def run_store(*argv):
    old = sys.argv
    sys.argv = ["vpnstore", *argv]
    buf = io.StringIO()
    try:
        with contextlib.redirect_stdout(buf):
            store.main()
        return 0, buf.getvalue()
    except SystemExit as exc:
        return exc.code, buf.getvalue()
    finally:
        sys.argv = old


def stored_vpns():
    try:
        return json.loads(store_path.read_text()).get("vpns", [])
    except (OSError, ValueError):
        return []


def emitted_vpns(out):
    try:
        return json.loads(out).get("vpns", [])
    except ValueError:
        return []


code, out = run_store("approve-hooks", "sxott", "0" * 64)
check(code == 1 and "changed after disclosure" in out,
      "approve-hooks refuses a hash that does not match the file")
check(all(v.get("hookApproval") is None for v in stored_vpns()),
      "refused approve-hooks stores nothing")
code, out = run_store("approve-hooks", "sxott", HASH)
check(code == 0
      and any(v.get("hookApproval") == ["PostUp = echo hi # inline"]
              for v in emitted_vpns(out)),
      "approve-hooks stores the disclosed list on a hash match")

# 14 remove refuses while the interface is up
orig_link_up = getattr(store, "link_up", None)
if orig_link_up is None:
    check(False, "store remove refuses while up (no link check)")
else:
    store.link_up = lambda name: True
    code, out = run_store("remove", "sxott")
    check(code == 1 and "is up" in out, "store remove refuses while up")
    check(any(v.get("name") == "sxott" for v in stored_vpns()),
          "refused remove keeps the entry")
    store.link_up = lambda name: False
    code, out = run_store("remove", "sxott")
    check(code == 0 and not any(v.get("name") == "sxott" for v in stored_vpns()),
          "store remove succeeds when down")
    store.link_up = orig_link_up

# 15 concurrent up/down: the per-name lock must hold through the route and
# record updates, not just verification. Pre-fix the snapshot was dropped
# before those updates, so an overlapping request could delete the first
# request's routes or record. Event-driven, no sleeps in the assertions.
evcalls = []
ev_in_routes = threading.Event()
ev_b_done = threading.Event()


def conc_sh(args, check=True, pass_fds=()):
    evcalls.append([str(a) for a in args])
    kind = args[1] if len(args) > 1 else ""
    if kind == "route" and args[2] == "replace":
        ev_in_routes.set()
        ev_b_done.wait(5)
    return subprocess.CompletedProcess(args, 0, "", "")


orig_sh = vpnh.sh
vpnh.sh = conc_sh
vpnh.link_state = lambda name: "down"
vpns["vpns"][0]["routes"] = [{"cidr": "10.9.0.0/16", "bypass": False}]
vpns_path.write_text(json.dumps(vpns))
vpnh.write_record("sxott", [("10.9.0.0/16", "sxott")])


def up_thread():
    with contextlib.redirect_stdout(io.StringIO()):
        vpnh.do_up(str(fail_quick), str(vpns_path), "sxott", HASH, fd)


t = threading.Thread(target=up_thread)
t.start()
check(ev_in_routes.wait(5), "up reaches the route loop")
b_refused = False
try:
    with contextlib.redirect_stderr(io.StringIO()):
        vpnh.do_down(str(fail_quick), str(vpns_path), "sxott", HASH, fd)
except SystemExit:
    b_refused = True
finally:
    ev_b_done.set()
t.join(10)

check(b_refused, "concurrent down refused while the lock is held")
check(not any(c[1] == "route" and c[2] == "del" for c in evcalls),
      "no route del runs during the concurrent window")
check(vpnh.record_path("sxott").exists()
      and "10.9.0.0/16" in vpnh.record_path("sxott").read_text(),
      "the completed up keeps its record")
check(not (vpnh.RUN_DIR / "sxott.conf").exists(),
      "the lock is released after the operation")
vpnh.sh = orig_sh

# 16 bare hook keys are disclosed by both mirrors: awg-quick evals them
BARE = tmp / "bare.conf"
BARE.write_bytes(b"[Interface]\nPrivateKey = k\nPostUp\n")
check(vpnh.hook_lines(BARE.read_bytes()) == ["PostUp"],
      "hook_lines discloses a bare hook key")
check(store.hooks_from(BARE.read_bytes()) == ["PostUp"],
      "store mirror discloses a bare hook key")
BAREPEER = tmp / "bare-peer.conf"
BAREPEER.write_bytes(b"[Peer]\nPostUp\n")
check(vpnh.hook_lines(BAREPEER.read_bytes()) == [],
      "bare hook key outside [Interface] is not disclosed")

# 17 a failure at snapshot creation must not leave the name locked:
# the cleanup covers the O_EXCL create, not just the write.
LOCKCFG = tmp / "locktest.conf"
LOCKCFG.write_bytes(b"[Interface]\nPrivateKey = k\n")
LOCKHASH = hashlib.sha256(LOCKCFG.read_bytes()).hexdigest()
real_open = os.open


def poison_open(path, flags, *a, **kw):
    if str(path).endswith("sxott.conf"):
        created_fd = real_open(path, flags, *a, **kw)
        os.close(created_fd)
        raise SystemExit(143)
    return real_open(path, flags, *a, **kw)


os.open = poison_open
try:
    vpnh.verified_config(str(LOCKCFG), LOCKHASH, "sxott")
    check(False, "poisoned snapshot create raises")
except SystemExit:
    check(True, "poisoned snapshot create raises")
finally:
    os.open = real_open
check(not (vpnh.RUN_DIR / "sxott.conf").exists(),
      "failed snapshot create leaves no locked name")

# 18 corrupt store entries (scalar path, non-dict route) fail cleanly
# instead of a traceback that leaves the panel with an empty list.
BAD = tmp / "bad-vpns.json"
BAD.write_text(json.dumps({"vpns": [
    {"name": "sxott", "path": 5,
     "routes": ["junk", {"cidr": "10.2.0.0/16", "bypass": False}]}]}))
old_store_path = store.VPNS_PATH
store.VPNS_PATH = BAD
try:
    code, out = run_store("add-route", "sxott", "10.3.0.0/16")
    check(code == 0 and "10.3.0.0/16" in out,
          "corrupt store entry handled without traceback")
except Exception as exc:  # pre-fix: AttributeError / TypeError escape
    check(False, f"corrupt store entry handled without traceback ({exc!r})")
finally:
    store.VPNS_PATH = old_store_path

# 19 hook values are disclosed unstripped: current wg-quick evals inline
# # without cutting, so the gate must show the whole value (awg-quick
# cuts; the unstripped value is the superset of both).
raw19 = b"[Interface]\nPostUp = echo a#; touch pwned\nPrivateKey = x\n"
hooks19 = vpnh.hook_lines(raw19)
check("PostUp = echo a#; touch pwned" in hooks19,
      "hook value disclosed unstripped")
check(store.hooks_from(raw19) == hooks19, "store mirror matches helper")

# 20 a held store lock blocks a second writer instead of racing it
# (pre-fix: no lock file, the second writer finishes immediately).
state20 = tmp / "state20"
lock20 = state20 / "omarchy-wgpvpn" / "vpns.json.lock"
lock20.parent.mkdir(parents=True)
fd20 = os.open(str(lock20), os.O_CREAT | os.O_RDWR, 0o600)
fcntl.flock(fd20, fcntl.LOCK_EX)
try:
    proc20 = subprocess.Popen(
        [sys.executable, str(REPO / "vpnstore"), "list"],
        env={**os.environ, "XDG_DATA_HOME": str(state20)},
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    time.sleep(0.6)
    blocked20 = proc20.poll() is None
    fcntl.flock(fd20, fcntl.LOCK_UN)
    code20 = proc20.wait(timeout=10)
    check(blocked20 and code20 == 0,
          "second store writer waits on the lock (pre-fix races)")
finally:
    fcntl.flock(fd20, fcntl.LOCK_UN)
    os.close(fd20)

# 21 first run on a fresh data dir works: the lock creates its parent.
fresh21 = tmp / "fresh21"
old21 = store.VPNS_PATH
store.VPNS_PATH = fresh21 / "omarchy-wgpvpn" / "vpns.json"
try:
    code21, out21 = run_store("list")
    check(code21 == 0 and '"vpns"' in out21,
          "first run creates the data dir")
except Exception as exc:
    check(False, f"first run creates the data dir ({exc!r})")
finally:
    store.VPNS_PATH = old21

print(f"\n{len(fails)} failure(s)")
sys.exit(1 if fails else 0)