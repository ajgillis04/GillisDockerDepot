#!/usr/bin/env python3
"""Netwatch: a quiet, read-only monitor for the home lab.

Every INTERVAL_MIN minutes it checks this machine's containers, mounts, disks,
backups and the local LLM, plus remote machines over forced-command SSH keys
(scripts/netwatch/collect.sh). It only speaks up when something is wrong:
each new problem goes to Home Assistant's notification bell (the machine
health webhook, level "info"), with a short explanation written by the local
LLM from the facts and log lines. When a problem clears, the same bell entry
is replaced with a "resolved" note. It never changes anything.

Usage: netwatch.py [--once] [--dry-run]
"""
import datetime as dt
import json
import os
import re
import shutil
import subprocess
import sys
import time
import traceback
import urllib.request

ENV = os.environ.get
INTERVAL_MIN = int(ENV("INTERVAL_MIN", "15"))
CONFIRM_RUNS = int(ENV("CONFIRM_RUNS", "2"))  # runs in a row before a problem is reported
HOST_LABEL = ENV("HOST_LABEL", "Forge")
REMOTES = [r.strip() for r in ENV("NETWATCH_HOSTS", "").split(",") if r.strip()]  # name=user@host
SSH_KEY = ENV("SSH_KEY_FILE", "/run/secrets/netwatch_ssh_key")
WEBHOOK_FILE = ENV("WEBHOOK_FILE", "/run/secrets/netwatch_webhook")
DOCKER_URL = ENV("DOCKER_URL", "http://netwatch-dockerproxy:2375")
OLLAMA_URL = ENV("OLLAMA_URL", "")
LLM_MODEL = ENV("LLM_MODEL", "gemma4:e4b")
EXPECT_LOADED = ENV("EXPECT_LOADED_MODEL", "")  # model that must stay loaded (doorbell)
LOCAL_DISKS = [d.split("=", 1) for d in ENV("LOCAL_DISKS", "").split(",") if "=" in d]
LOCAL_MOUNTS = [m for m in ENV("LOCAL_MOUNTS", "").split(",") if m]
BACKUP_DIR = ENV("BACKUP_DIR", "")
BACKUP_MAX_H = float(ENV("BACKUP_MAX_HOURS", "26"))
DISK_WARN = int(ENV("DISK_WARN_PCT", "90"))
REMOTE_DISK_WARN = int(ENV("REMOTE_DISK_WARN_PCT", "85"))
NIGHTLY_MAX_H = float(ENV("NIGHTLY_MAX_HOURS", "26"))
WEEKLY_MAX_H = float(ENV("WEEKLY_MAX_HOURS", "198"))  # 8 days + a little
SYNC_BEHIND_H = float(ENV("SYNC_BEHIND_HOURS", "48"))  # off-site copy may lag this long
CRON_PILEUP = int(ENV("CRON_PILEUP", "3"))  # Nextcloud cron.php runs at once
IGNORE = re.compile(ENV("IGNORE_CONTAINERS", "") or r"(?!x)x")
STATE_FILE = ENV("STATE_FILE", "/data/state.json")
KNOWN_HOSTS = ENV("KNOWN_HOSTS_FILE", "/data/known_hosts")
SIGNAL_EXIT = {"0", "137", "143"}  # normal stop or docker stop / kill

ANSI = re.compile(r"\x1b\[[0-9;]*m")
MAC = re.compile(r"\b([0-9a-f]{2}(?::[0-9a-f]{2}){5})\b", re.I)


def log(msg):
    print(f"{dt.datetime.now():%Y-%m-%d %H:%M:%S} {msg}", flush=True)


def now():
    return time.time()


# ---------------------------------------------------------------- problems

class Findings:
    def __init__(self):
        self.issues = {}   # key -> dict(host, title, detail, logs)
        self.events = []   # one-shot notices (new devices)
        self.restarts = {}  # host/name -> restart count, for the next run

    def issue(self, key, host, title, detail, logs=""):
        self.issues[key] = {"host": host, "title": title, "detail": detail, "logs": logs}

    def event(self, host, title, detail):
        self.events.append({"host": host, "title": title, "detail": detail, "logs": ""})


def check_containers(f, host, containers, logs, prev_restarts):
    """containers: list of dicts name, status, health, restarts, policy, exit."""
    for c in containers:
        name = c["name"]
        if IGNORE.search(name):
            continue
        key = f"{host}/{name}"
        lg = logs.get(name, "")
        prev = prev_restarts.get(key)
        f.restarts[key] = c["restarts"]
        if c["status"] == "restarting":
            f.issue(f"{key}:down", host, f"{host}: {name} keeps restarting",
                    f"{name} on {host} is stuck restarting (restart count {c['restarts']}).", lg)
        elif c["status"] == "exited" and c["exit"] not in SIGNAL_EXIT and c["policy"] != "no":
            f.issue(f"{key}:down", host, f"{host}: {name} stopped",
                    f"{name} on {host} exited with code {c['exit']} and is not running.", lg)
        elif prev is not None and c["restarts"] > prev:
            f.issue(f"{key}:crash", host, f"{host}: {name} crashing",
                    f"{name} on {host} crashed and was restarted {c['restarts'] - prev} time(s) "
                    f"since the last check.", lg)
        if c["health"] == "unhealthy" and c["status"] == "running":
            f.issue(f"{key}:health", host, f"{host}: {name} unhealthy",
                    f"{name} on {host} is running but its health check is failing.", lg)


# ---------------------------------------------------------------- this machine

def http_json(url, timeout=15, data=None):
    req = urllib.request.Request(url, data=data,
                                 headers={"Content-Type": "application/json"} if data else {})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.loads(r.read().decode())


def docker_logs(cid, tail=20):
    url = f"{DOCKER_URL}/containers/{cid}/logs?stdout=1&stderr=1&tail={tail}"
    with urllib.request.urlopen(url, timeout=15) as r:
        raw = r.read()
    out, i = [], 0
    # Non-TTY logs are framed: 1 byte stream, 3 zero bytes, 4 bytes length.
    if raw[:1] in (b"\x01", b"\x02") and raw[1:4] == b"\0\0\0":
        while i + 8 <= len(raw):
            n = int.from_bytes(raw[i + 4:i + 8], "big")
            out.append(raw[i + 8:i + 8 + n])
            i += 8 + n
        raw = b"".join(out)
    text = ANSI.sub("", raw.decode(errors="replace"))
    return "\n".join(line[:300] for line in text.splitlines()[-tail:])


def check_local(f, state):
    host = HOST_LABEL
    # Containers, through the read-only socket proxy.
    try:
        listing = http_json(f"{DOCKER_URL}/containers/json?all=1")
        containers, logs = [], {}
        for item in listing:
            ins = http_json(f"{DOCKER_URL}/containers/{item['Id']}/json")
            st = ins["State"]
            c = {"name": ins["Name"].lstrip("/"), "status": st["Status"],
                 "health": (st.get("Health") or {}).get("Status", ""),
                 "restarts": int(ins.get("RestartCount", 0)),
                 "policy": ins["HostConfig"]["RestartPolicy"]["Name"] or "no",
                 "exit": str(st.get("ExitCode", 0))}
            containers.append(c)
            bad = (c["status"] == "restarting"
                   or (c["status"] == "running" and c["health"] == "unhealthy")
                   or (c["status"] == "exited" and c["exit"] not in SIGNAL_EXIT))
            if bad:
                try:
                    logs[c["name"]] = docker_logs(item["Id"])
                except Exception as e:  # logs are a nice-to-have
                    logs[c["name"]] = f"(could not read logs: {e})"
        check_containers(f, host, containers, logs, state.get("restarts", {}))
    except Exception as e:
        f.issue(f"{host}:docker", host, f"{host}: Netwatch can't read Docker",
                f"The Docker socket proxy did not answer: {e}")

    # Network drives (CIFS) mounted on the host. Needs pid: host.
    if LOCAL_MOUNTS:
        try:
            with open("/proc/1/mounts") as fh:
                mounted = {line.split()[1] for line in fh if len(line.split()) > 2}
            for m in LOCAL_MOUNTS:
                if m not in mounted:
                    f.issue(f"{host}:mount:{m}", host, f"{host}: {m} not mounted",
                            f"The network drive {m} is not mounted on {host}. Containers that use it "
                            f"see an empty folder. Fix with 'sudo mount -a' in WSL, then restart the "
                            f"containers that use it (Open WebUI's knowledge folder, Kometa).")
        except Exception as e:
            f.issue(f"{host}:mounts", host, f"{host}: Netwatch can't read mounts", str(e))

    # Disk space.
    for label, path in LOCAL_DISKS:
        try:
            u = shutil.disk_usage(path)
            pct = round(100 * u.used / u.total)
            if pct >= DISK_WARN:
                f.issue(f"{host}:disk:{label}", host, f"{host}: {label} disk {pct}% full",
                        f"{label} on {host} is {pct}% full ({u.free / 1e9:.0f} GB free).")
        except Exception as e:
            f.issue(f"{host}:disk:{label}", host, f"{host}: can't check {label} disk", str(e))

    # Nightly Open WebUI backup.
    if BACKUP_DIR:
        try:
            files = [os.path.join(BACKUP_DIR, n) for n in os.listdir(BACKUP_DIR)]
            newest = max((os.path.getmtime(p) for p in files), default=0)
            age_h = (now() - newest) / 3600
            if age_h > BACKUP_MAX_H:
                when = dt.datetime.fromtimestamp(newest).strftime("%Y-%m-%d %H:%M") if newest else "never"
                f.issue(f"{host}:llm-backup", host, f"{host}: Open WebUI backup is late",
                        f"The newest Open WebUI backup is from {when} ({age_h:.0f} h ago). "
                        f"It should run every night at 04:00 (llm-backup container).")
        except Exception as e:
            f.issue(f"{host}:llm-backup", host, f"{host}: can't check Open WebUI backups", str(e))

    # The doorbell needs its model loaded all the time.
    if OLLAMA_URL and EXPECT_LOADED:
        try:
            loaded = [m["name"] for m in http_json(f"{OLLAMA_URL}/api/ps").get("models", [])]
            if EXPECT_LOADED not in loaded:
                f.issue(f"{host}:ollama-model", host, f"{host}: doorbell model not loaded",
                        f"Ollama has {', '.join(loaded) or 'no model'} loaded instead of {EXPECT_LOADED}, "
                        f"so doorbell descriptions will be slow or fail. Fix: docker exec ollama.{host} "
                        f"ollama stop <other model>, then ollama run --keepalive=-1s {EXPECT_LOADED} hello.")
        except Exception as e:
            f.issue(f"{host}:ollama", host, f"{host}: Ollama not answering", f"{OLLAMA_URL}: {e}")


# ---------------------------------------------------------------- remote machines

def ssh_key_path():
    # Secrets on a Windows drive show as mode 777, which ssh refuses: copy to 600.
    dst = "/tmp/netwatch_key"
    if not os.path.exists(dst):
        shutil.copyfile(SSH_KEY, dst)
        os.chmod(dst, 0o600)
    return dst


def wsl_gateway():
    """Windows side of WSL: the host's default gateway (needs pid: host)."""
    with open("/proc/1/net/route") as fh:
        for line in fh.readlines()[1:]:
            p = line.split()
            if p[1] == "00000000":
                return ".".join(str(b) for b in bytes.fromhex(p[2])[::-1])
    raise RuntimeError("no default route found for wslhost")


def collect(target):
    # target: user@host or user@host:port; host "wslhost" = this PC's Windows side,
    # for machines only Windows can reach (WireGuard peers through a portproxy).
    port = "22"
    m = re.match(r"^(.*?):(\d+)$", target)
    if m:
        target, port = m.group(1), m.group(2)
    if target.endswith("@wslhost"):
        target = target[:-len("wslhost")] + wsl_gateway()
    cmd = ["ssh", "-i", ssh_key_path(), "-p", port, "-o", "BatchMode=yes", "-o", "ConnectTimeout=10",
           "-o", "StrictHostKeyChecking=accept-new", "-o", f"UserKnownHostsFile={KNOWN_HOSTS}",
           "-o", "LogLevel=ERROR", "-T", target]
    r = subprocess.run(cmd, capture_output=True, text=True, timeout=300, stdin=subprocess.DEVNULL)
    if r.returncode != 0 or "@@role" not in r.stdout:
        raise RuntimeError((r.stderr or r.stdout or f"exit {r.returncode}").strip()[:300])
    sections, cur = {}, None
    for line in r.stdout.splitlines():
        if line.startswith("@@role ") or line.startswith("@@time "):
            sections[line[2:6]] = line[7:].strip()
        elif line == "@@end":
            cur = None
        elif line.startswith("@@"):
            cur = line[2:].strip()
            sections[cur] = []
        elif cur is not None:
            sections[cur].append(ANSI.sub("", line))
    return sections


def parse_ts(text):
    m = re.search(r"(\d{4}-\d{2}-\d{2})[T ](\d{2}:\d{2}:\d{2})", text)
    if not m:
        return None
    return dt.datetime.strptime(f"{m.group(1)} {m.group(2)}", "%Y-%m-%d %H:%M:%S").timestamp()


def check_remote(f, state, name, target):
    try:
        s = collect(target)
    except Exception as e:
        f.issue(f"{name}:ssh", name, f"{name}: Netwatch can't reach it",
                f"The read-only check over SSH failed: {e}")
        return
    containers = []
    for line in s.get("containers", []):
        p = line.split("|")
        if len(p) >= 6:
            containers.append({"name": p[0].lstrip("/"), "status": p[1], "health": p[2],
                               "restarts": int(p[3] or 0), "policy": p[4] or "no", "exit": p[5]})
    logs, cur = {}, None
    for line in s.get("logs", []):
        if line.startswith("## "):
            cur = line[3:].strip()
            logs[cur] = ""
        elif cur:
            logs[cur] += line + "\n"
    check_containers(f, name, containers, logs, state.get("restarts", {}))

    for line in s.get("df", []):
        p = line.split()
        if len(p) >= 6 and p[4].endswith("%"):
            pct = int(p[4].rstrip("%"))
            if pct >= REMOTE_DISK_WARN:
                f.issue(f"{name}:disk:{p[5]}", name, f"{name}: {p[5]} {pct}% full",
                        f"{p[5]} on {name} is {pct}% full ({int(p[3]) / 1e6:.0f} GB free).")

    check_raid(f, name, s.get("mdstat", []))

    if s.get("role") == "pi":
        last = parse_ts(" ".join(s.get("nebula", [])))
        if not last or now() - last > NIGHTLY_MAX_H * 3600:
            f.issue(f"{name}:nebula", name, f"{name}: Pi-hole sync is late",
                    "nebula-sync has not logged 'Sync completed' in the last "
                    f"{NIGHTLY_MAX_H:.0f} h, so the two Pi-holes may differ. Check "
                    "docker logs nebula-sync on the Pi (a 401 means a password changed).")
        grav = " ".join(s.get("gravitylog", []))
        last = parse_ts(grav)
        if not last or now() - last > NIGHTLY_MAX_H * 3600 or "end" not in grav:
            f.issue(f"{name}:gravity", name, f"{name}: blocklist update is late",
                    f"The nightly blocklist (gravity) update log's last line is: {grav or 'missing'}.")

    if s.get("role") == "brainiac":
        lines = [l for l in s.get("vwsync", []) if l.strip()]
        last = lines[-1] if lines else ""
        ok = [l for l in lines if " ok: " in l]
        ts = parse_ts(ok[-1]) if ok else None
        if "FAILED" in last or not ts or now() - ts > NIGHTLY_MAX_H * 3600:
            f.issue(f"{name}:vwsync", name, f"{name}: Vaultwarden standby copy is stale",
                    "The nightly copy of the password vault to the standby on Brainiac (03:30) "
                    f"has not succeeded in the last {NIGHTLY_MAX_H:.0f} h. Last log line: "
                    f"{last or 'none'}. Log: appdata/_backups/vaultwarden/sync.log on Brainiac.")

    check_vpn_routes(f, name, s.get("vpnroutes", []))
    if s.get("role") == "nas":
        check_backups(f, name, s.get("backups", []))
        check_syncthing(f, state, name, s.get("syncthing", []))
        cron = "".join(s.get("cronphp", [])).strip()
        if cron.isdigit() and int(cron) >= CRON_PILEUP:
            f.issue(f"{name}:nextcloud-cron", name, f"{name}: Nextcloud cron piling up",
                    f"{cron} Nextcloud cron.php runs are going at once on {name}; they pile up when one "
                    "hangs and slow the whole NAS. Check the nextcloud-cron container's logs; restarting "
                    "it clears the stuck runs.")

    if s.get("role") == "nas" and "leases" in s:
        check_devices(f, state, name, s)


def check_raid(f, name, lines):
    """Linux software RAID: a '_' in [UU_U] means a missing disk; recovery/resync means a rebuild."""
    md = None
    for line in lines:
        m = re.match(r"^(md\d+)\s*:\s*(\S+)\s+(\S+)?", line)
        if m:
            md = m.group(1)
            if "(F)" in line:
                f.issue(f"{name}:raid:{md}:failed", name, f"{name}: RAID {md} has a failed disk",
                        f"Software RAID {md} on {name} lists a failed member: {line.strip()}. "
                        f"Check Storage & Snapshots on the NAS now.")
            if m.group(2) != "active":
                f.issue(f"{name}:raid:{md}", name, f"{name}: RAID {md} not active",
                        f"Software RAID {md} on {name} is '{m.group(2)}': {line.strip()}")
            continue
        if not md:
            continue
        st = re.search(r"\[(\d+)/(\d+)\]\s*\[([U_]+)\]", line)
        # QNAP's system arrays (md9, md13) have 128 slots with most empty: skip those.
        if st and int(st.group(1)) <= 32 and int(st.group(2)) < int(st.group(1)):
            f.issue(f"{name}:raid:{md}", name, f"{name}: RAID {md} degraded",
                    f"Software RAID {md} on {name} is missing a disk ({st.group(2)} of "
                    f"{st.group(1)} working, {st.group(3)}). Check Storage & Snapshots on the NAS now; "
                    f"another disk failure could lose the volume.")
        rb = re.search(r"(recovery|resync|reshape)\s*=\s*([\d.]+%)", line)
        if rb:
            f.issue(f"{name}:raid:{md}:{rb.group(1)}", name, f"{name}: RAID {md} {rb.group(1)}",
                    f"Software RAID {md} on {name} is in {rb.group(1)} ({rb.group(2)} done). "
                    f"Expect slower disks until it finishes.")


def check_vpn_routes(f, name, lines):
    """Containers that use another container's network (Gluetun): owner present, VPN route up."""
    for line in lines:
        p = line.split()
        if len(p) < 3 or IGNORE.search(p[0]):
            continue
        c, owner, ifaces = p[0], p[1], [i for i in p[2].split(",") if i]
        if owner != "running":
            f.issue(f"{name}/{c}:vpn", name, f"{name}: {c} lost its VPN network",
                    f"{c} uses another container's network (Gluetun), but that container is "
                    f"'{owner}'. {c} keeps running with no network. Fix: start Gluetun, then recreate {c}.")
        elif not any(i.startswith(("tun", "wg")) for i in ifaces):
            f.issue(f"{name}/{c}:vpn", name, f"{name}: {c} has no VPN route",
                    f"{c} has no tunnel interface (routes: {', '.join(ifaces) or 'none'}). This happens "
                    f"when Gluetun restarts: {c} is left on the old, dead network. Fix: restart {c}.")


def check_backups(f, name, lines):
    for line in lines:
        p = line.split()
        if len(p) < 2 or not p[1].isdigit():
            continue
        kind, age_h = p[0], (now() - int(p[1])) / 3600
        when = dt.datetime.fromtimestamp(int(p[1])).strftime("%a %Y-%m-%d %H:%M")
        if kind.startswith("hbs:"):
            job = kind[4:].replace("_", " ")
            if age_h > 60 * 24:  # not used any more (old jobs stay listed)
                continue
            if age_h > WEEKLY_MAX_H:
                f.issue(f"{name}:backup:{job}", name, f"{name}: backup '{job}' is late",
                        f"Hybrid Backup Sync job '{job}' last ran {when}. Check it in Hybrid Backup Sync.")
            skipped = int(p[2]) if len(p) > 2 and p[2].isdigit() else 0
            if skipped:
                first = " ".join(p[3:]).replace("_", " ")[:200]
                f.issue(f"{name}:backup:{job}:skipped", name, f"{name}: backup '{job}' skipped {skipped} file(s)",
                        f"The last run of '{job}' ({when}) skipped {skipped} file(s), which is why it "
                        f"reports 'finished with errors'. First one: {first}")
            continue
        if kind == "offline":
            result = p[2] if len(p) > 2 else "?"
            detail = " ".join(p[3:]).replace("_", " ")
            if age_h > 35 * 24:
                f.issue(f"{name}:backup:offline", name, f"{name}: offline USB backup is late",
                        f"The monthly offline USB backup last ran {when}. It runs on the 1st at 10:00 "
                        "(scripts/offline-usb-backup.sh, log offline-backup.log in GilAdmin's home).")
            if result != "ok":
                f.issue(f"{name}:backup:offline:{result}", name, f"{name}: offline USB backup {result}",
                        f"The offline USB backup on {when} ended '{result}': {detail}")
            continue
        label = {"container": "weekly container backup", "photos": "weekly photo copy",
                 "homeassistant": "Home Assistant backup"}.get(kind, kind)
        if age_h > WEEKLY_MAX_H:
            f.issue(f"{name}:backup:{kind}", name, f"{name}: {label} is late",
                    f"The {label} last ran {when} ({age_h / 24:.0f} days ago); it should run weekly.")
        if kind == "container" and len(p) >= 4:
            if p[2] not in ("0", "") or p[3] not in ("0", ""):
                f.issue(f"{name}:backup:container:failed", name, f"{name}: container backup had failures",
                        f"The weekly container backup on {when} ended with status {p[2]} and {p[3]} "
                        "failure(s). See backup_log.txt in the Docker backup folder.")
        if kind == "photos" and len(p) >= 4:
            if p[2] == "0":
                f.issue(f"{name}:backup:photos:unfinished", name, f"{name}: photo copy didn't finish",
                        f"The weekly photo copy on {when} has no 'Run completed' line in its log.")
            elif p[3] not in ("0", ""):
                f.issue(f"{name}:backup:photos:error", name, f"{name}: photo copy had errors",
                        f"The weekly photo copy on {when} logged {p[3]} rsync error(s). "
                        "See UserPhotosBackToMainPhotos.log in GilAdmin's home.")


def check_syncthing(f, state, name, lines):
    """Off-site copy: remote connected, folders error-free, remote caught up within SYNC_BEHIND_H."""
    me, conns, stats, types = "", {}, {}, {}
    behind = state.setdefault("sync_behind", {})
    seen_keys = set()
    for line in lines:
        tag, _, rest = line.partition(" ")
        try:
            if tag == "me":
                me = rest.strip()
            elif tag == "connections":
                conns = {k.split("-")[0]: v for k, v in json.loads(rest)["connections"].items()}
            elif tag == "stats":
                stats = {k.split("-")[0]: v for k, v in json.loads(rest).items()}
            elif tag == "folder":
                fid, ftype, js = rest.split(" ", 2)
                types[fid] = ftype
                st = json.loads(js)
                if st.get("errors") or st.get("pullErrors"):
                    f.issue(f"{name}:sync:{fid}:errors", name, f"{name}: Syncthing errors in {fid}",
                            f"Syncthing folder {fid} reports {st.get('errors')} error(s) and "
                            f"{st.get('pullErrors')} pull error(s). See the Syncthing web page.")
            elif tag == "completion":
                fid, dev, js = rest.split(" ", 2)
                if types.get(fid) == "receiveonly":
                    continue  # the other side sends this one; its completion is theirs
                c = json.loads(js)
                key = f"{fid}/{dev}"
                seen_keys.add(key)
                if c.get("completion", 100) < 100 and c.get("needBytes", 0) > 0:
                    since = behind.setdefault(key, int(now()))
                    if now() - since > SYNC_BEHIND_H * 3600:
                        f.issue(f"{name}:sync:{key}", name, f"{name}: off-site copy of {fid} is behind",
                                f"Syncthing folder {fid} is {c['completion']:.1f}% done at the other NAS "
                                f"({c['needBytes'] / 1e9:.1f} GB, {c.get('needItems', 0)} files to go) "
                                f"and has been behind since "
                                f"{dt.datetime.fromtimestamp(since):%a %Y-%m-%d %H:%M}.")
                else:
                    behind.pop(key, None)
        except (ValueError, KeyError) as e:
            log(f"syncthing line not understood ({e}): {line[:120]}")
    for dev, st in stats.items():
        if dev == me:
            continue
        if not conns.get(dev, {}).get("connected"):
            last = parse_ts(st.get("lastSeen", "")) or 0
            if now() - last > 24 * 3600:
                f.issue(f"{name}:sync:{dev}:offline", name, f"{name}: off-site Syncthing partner offline",
                        f"Syncthing device {dev} (the off-site NAS) hasn't connected since "
                        f"{st.get('lastSeen', 'never')[:16].replace('T', ' ')}.")


def check_devices(f, state, name, s):
    known = {m.lower() for m in MAC.findall(" ".join(s.get("reservations", [])))}
    seen = state.setdefault("seen_macs", {})
    first_run = not state.get("devices_seeded")
    for line in s.get("leases", []):
        p = line.split()
        if len(p) < 4:
            continue
        mac, ip, hostname = p[1].lower(), p[2], p[3]
        if mac in known or mac in seen:
            continue
        seen[mac] = {"first": int(now()), "ip": ip, "name": hostname}
        if first_run:
            continue
        private = int(mac[1], 16) & 2
        kind = ("It uses a private (random) MAC address, which phones, tablets and guests' devices do."
                if private else "It has a fixed hardware MAC address.")
        f.event(name, f"New device on the network: {hostname if hostname != '*' else ip}",
                f"A device not seen before got an address from the DHCP server: name "
                f"'{hostname}', IP {ip}, MAC {mac}. {kind} If you don't recognise it, look it up in "
                f"the Pi-hole DHCP page; add a reservation if it should stay.")
    state["devices_seeded"] = True


# ---------------------------------------------------------------- reporting

def explain(item):
    """Ask the local LLM for a short plain-English explanation; fall back to the facts."""
    if not OLLAMA_URL:
        return ""
    prompt = (f"Monitoring finding on a home network:\n{item['detail']}\n")
    if item["logs"]:
        prompt += f"\nLast log lines:\n{item['logs'][-3000:]}\n"
    prompt += ("\nIn 2 to 4 short sentences, plain Canadian English, no headings or lists: say what "
               "is wrong, the likely cause if the logs show it (if they don't, say so), and what to "
               "check first. Use only the facts above; don't guess commands or settings.")
    body = json.dumps({"model": LLM_MODEL, "stream": False, "keep_alive": -1,
                       "messages": [{"role": "user", "content": prompt}]}).encode()
    try:
        r = http_json(f"{OLLAMA_URL}/api/chat", timeout=180, data=body)
        text = (r.get("message") or {}).get("content", "").strip()
        text = re.sub(r"<think>.*?</think>", "", text, flags=re.S).strip()
        return text
    except Exception as e:
        log(f"LLM explanation failed: {e}")
        return ""


def webhook_url():
    with open(WEBHOOK_FILE) as fh:
        text = fh.read()
    m = re.search(r"https?://\S+", text)
    if not m:
        raise RuntimeError("no URL in the webhook file")
    return m.group(0).strip("'\"")


def send(title, message, dry):
    payload = {"host": "Netwatch", "level": "info", "title": title, "message": message}
    if dry:
        log(f"[dry-run] {title}\n    {message}")
        return
    data = json.dumps(payload).encode()
    req = urllib.request.Request(webhook_url(), data=data,
                                 headers={"Content-Type": "application/json"}, method="POST")
    urllib.request.urlopen(req, timeout=15).read()
    log(f"sent: {title}")


def load_state():
    try:
        with open(STATE_FILE) as fh:
            return json.load(fh)
    except FileNotFoundError:
        return {}


def save_state(state):
    tmp = STATE_FILE + ".tmp"
    with open(tmp, "w") as fh:
        json.dump(state, fh, indent=1, sort_keys=True)
    os.replace(tmp, STATE_FILE)


def run_once(dry=False):
    state = load_state()
    f = Findings()
    check_local(f, state)
    for r in REMOTES:
        name, _, target = r.partition("=")
        check_remote(f, state, name.strip(), target.strip())
    state["restarts"] = {**state.get("restarts", {}), **f.restarts}

    active = state.setdefault("issues", {})
    stamp = dt.datetime.now().strftime("%a %H:%M")
    for key, item in f.issues.items():
        rec = active.setdefault(key, {"title": item["title"], "first": int(now()),
                                      "runs": 0, "notified": False})
        rec["runs"] += 1
        if not rec["notified"] and rec["runs"] >= CONFIRM_RUNS:
            text = explain(item)
            msg = item["detail"] + (f"\n\n{text}" if text else "") + f"\n\n(Netwatch, {stamp})"
            send(rec["title"], msg, dry)
            rec["notified"] = True
    for key in [k for k in active if k not in f.issues]:
        rec = active.pop(key)
        if rec.get("notified"):
            send(rec["title"], f"Resolved: this is back to normal. (Netwatch, {stamp})", dry)
    for ev in f.events:  # the facts say it all; no LLM needed
        send(ev["title"], ev["detail"] + f"\n\n(Netwatch, {stamp})", dry)

    state["last_run"] = int(now())
    if not dry:
        save_state(state)
    log(f"run done: {len(f.issues)} problem(s), {len(f.events)} event(s)")
    for key, item in f.issues.items():
        log(f"  - {key}: {item['title']}")


def main():
    once = "--once" in sys.argv
    dry = "--dry-run" in sys.argv
    while True:
        try:
            run_once(dry)
        except Exception:
            log("run failed:\n" + traceback.format_exc())
        if once:
            return
        time.sleep(INTERVAL_MIN * 60 - (time.time() % 60))


if __name__ == "__main__":
    main()
