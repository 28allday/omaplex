#!/usr/bin/env python3
"""OmaPlex power schedule: switch the computer off and back on at set times.

    schedule.py state           JSON for the panel: the week, next off and on,
                                and how the last switch-off went
    schedule.py apply <7 days>  save a schedule and (re)start its timer (root)
    schedule.py run             switch off now if the schedule says so (root)
    schedule.py refresh         put this version in charge of a schedule saved
                                by an earlier one, times unchanged (root)

`apply` takes one word for each day, Monday first: "-" to stay on, or
"HH:MM-HH:MM" for the off and on times. An off time before 06:00 belongs to
the end of that day, so Monday 00:30 is half past midnight on Tuesday morning.

The schedule is /etc/omaplex/schedule.conf, one line for each switch-off:

    # day  off    on
    tue    00:00  08:00
    sat    01:30  09:00

"day" is the day the off time falls on. The computer comes back on at the
first "on" time after it switches off, the same day or the next.

`apply` copies this file to /usr/local/lib/omaplex/omaplex-schedule, and a
systemd timer runs that copy as root at each off time. `run` then:

  * waits (checking every 5 minutes) while someone is watching something, a
    long disk job is running, or Plex is running but can't be asked, and
    gives up when the on time arrives;
  * sets the computer's clock alarm for the on time and powers off.

The alarm is always given as an absolute moment (seconds since 1970), never
as a clock time, so summer and winter time changes can't shift it.
"""

import datetime
import hashlib
import http.client
import json
import os
import pwd
import re
import subprocess
import sys
import time

CONF = "/etc/omaplex/schedule.conf"
ROOT_COPY = "/usr/local/lib/omaplex/omaplex-schedule"
SERVICE_FILE = "/etc/systemd/system/omaplex-poweroff.service"
TIMER_FILE = "/etc/systemd/system/omaplex-poweroff.timer"
TIMER = "omaplex-poweroff.timer"
SERVICE = "omaplex-poweroff.service"
# How long a scheduler that is asked to stop gets to exit.
STOP_WAIT_SECONDS = 20
SYSTEMCTL = "/usr/bin/systemctl"
# systemctl's exit status for a unit that isn't installed.
UNIT_NOT_LOADED = 5
STATE_DIR = "/var/lib/omaplex"
LAST_FILE = STATE_DIR + "/last-off"
TEST_FILE = STATE_DIR + "/wake-test"
POSTPONED_FILE = "/run/omaplex/postponed"
PREFS = "/var/lib/plex/Plex Media Server/Preferences.xml"
PLEX_SERVICE = "plexmediaserver.service"
PLEX_HOST = "127.0.0.1"
PLEX_PORT = 32400
# The kernel's own list of TCP sockets, with the account that owns each.
PROC_TCP = ("/proc/net/tcp", "/proc/net/tcp6")
MAX_PROC_TCP = 8 * 1024 * 1024
MAX_PLEX_BODY = 2 * 1024 * 1024

# Omarchy's own record of Passwordless Login (Setup > Security).
PASSWORDLESS_STATE = "/var/lib/omarchy/passwordless-login"
PASSWORDLESS_DROPIN = "/etc/mkinitcpio.conf.d/99-omarchy-passwordless-login.conf"

DAYS = ("mon", "tue", "wed", "thu", "fri", "sat", "sun")
SYSTEMD_DAYS = ("Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun")
LINE = re.compile(r"^(mon|tue|wed|thu|fri|sat|sun)\s+([01]\d|2[0-3]):([0-5]\d)\s+([01]\d|2[0-3]):([0-5]\d)$")
SLOT = re.compile(r"^(?:-|([01]\d|2[0-3]):([0-5]\d)-([01]\d|2[0-3]):([0-5]\d))$")
# An off time before this many minutes past midnight counts as the end of
# the day before.
LATE_NIGHT = 360
MAX_CONF = 4096
# Powering off for less than this isn't worth it, and risks the alarm being
# missed while the computer is still shutting down.
MIN_OFF_SECONDS = 300
RECHECK_SECONDS = 300
# Programs that mean a long disk job is in progress.
BUSY_PROGRAMS = ("Plex Transcoder", "ffmpeg", "mkvmerge", "makemkvcon", "HandBrakeCLI")
# How close to the alarm a start has to be to count as "came back by itself".
WAKE_EARLY = 120
WAKE_LATE = 900


def parse(path=CONF):
    """Return [(weekday 0-6, off minutes, on minutes)]; raise ValueError if bad."""
    try:
        with open(path, "r", encoding="utf-8") as fh:
            text = fh.read(MAX_CONF + 1)
    except FileNotFoundError:
        return []
    if len(text) > MAX_CONF:
        raise ValueError("schedule file is too large")
    entries = []
    for raw in text.splitlines():
        line = raw.split("#", 1)[0].strip().lower()
        if not line:
            continue
        m = LINE.match(line)
        if not m:
            raise ValueError(f"can't read this line: {raw.strip()[:60]}")
        off = int(m.group(2)) * 60 + int(m.group(3))
        on = int(m.group(4)) * 60 + int(m.group(5))
        if off == on:
            raise ValueError("the off and on times are the same")
        entries.append((DAYS.index(m.group(1)), off, on))
    if len({(d, off) for d, off, _ in entries}) != len(entries):
        raise ValueError("two lines switch off at the same moment")
    return entries


def clock(minutes):
    return f"{minutes // 60:02d}:{minutes % 60:02d}"


def week(entries):
    """The schedule as the panel shows it: seven days, Monday first."""
    days = [None] * 7
    for weekday, off, on in entries:
        slot = (weekday - 1) % 7 if off < LATE_NIGHT else weekday
        days[slot] = {"off": clock(off), "on": clock(on)}
    return days


def local_epoch(day, minutes):
    """The moment a clock time happens on a date, as seconds since 1970."""
    naive = datetime.datetime.combine(day, datetime.time(minutes // 60, minutes % 60))
    return naive.timestamp()


def windows(entries, now):
    """Every (off, on) pair near now, as epoch seconds, soonest first."""
    today = datetime.datetime.fromtimestamp(now).date()
    out = []
    for weekday, off_min, on_min in entries:
        for week in (-1, 0, 1):
            day = today + datetime.timedelta(days=(weekday - today.weekday()) + 7 * week)
            off = local_epoch(day, off_min)
            on_day = day if on_min > off_min else day + datetime.timedelta(days=1)
            out.append((off, local_epoch(on_day, on_min)))
    return sorted(out)


def current_window(entries, now):
    """The off period now falls in, if any."""
    hits = [w for w in windows(entries, now) if w[0] <= now < w[1]]
    # If two overlap, the one that ends last keeps the computer off longest.
    return max(hits, key=lambda w: w[1]) if hits else None


def next_window(entries, now):
    for w in windows(entries, now):
        if w[0] > now:
            return w
    return None


def boot_times():
    """When each start of this computer began, oldest first (epoch seconds)."""
    try:
        out = subprocess.run(
            ["/usr/bin/journalctl", "--list-boots", "-o", "json", "--no-pager"],
            capture_output=True, text=True, timeout=5, check=False,
        ).stdout
        boots = json.loads(out) if out.strip() else []
        return sorted(int(b["first_entry"]) // 1000000 for b in boots if isinstance(b, dict))
    except (OSError, ValueError, KeyError, TypeError, subprocess.TimeoutExpired):
        return []


def start_up_lock():
    """Whether this computer can start with nobody there to type a password.

    "open": yes. "locked": its drive is encrypted and asks for the password
    at every start, so it would switch on and then wait. "limited": Omarchy's
    Passwordless Login is on, but only for the next start or few.
    """
    try:
        source = subprocess.run(["/usr/bin/findmnt", "-no", "SOURCE", "/"],
                                capture_output=True, text=True, timeout=5, check=False).stdout.strip()
        source = source.split("[", 1)[0]
        if not source.startswith("/dev/"):
            return "open"
        chain = subprocess.run(["/usr/bin/lsblk", "-nsrpo", "NAME,TYPE,FSTYPE", source],
                               capture_output=True, text=True, timeout=5, check=False).stdout
    except (OSError, subprocess.TimeoutExpired):
        return "open"
    encrypted = any(len(f) > 1 and (f[1] == "crypt" or "crypto_LUKS" in f[2:])
                    for f in (line.split() for line in chain.splitlines()))
    if not encrypted:
        return "open"
    try:
        with open(PASSWORDLESS_STATE, "r", encoding="utf-8") as fh:
            text = fh.read(1024)
    except OSError:
        return "locked"
    if not os.path.exists(PASSWORDLESS_DROPIN):
        return "locked"
    return "open" if re.search(r"^MODE=always$", text, re.M) else "limited"


def read_pair(path):
    """Two whole numbers from a small state file, or None."""
    try:
        with open(path, "r", encoding="ascii") as fh:
            parts = fh.read(64).split()
        return int(parts[0]), int(parts[1])
    except (OSError, ValueError, IndexError):
        return None


def wake_result(pair, boots):
    """How a power-off went: '', 'ok', 'hung' or 'late'.

    Judged on the first start after it, so restarting the computer later in
    the day doesn't turn a good result into a bad one.
    """
    if not pair:
        return ""
    off, wake = pair
    after = [b for b in boots if b > off]
    if not after:
        return ""  # hasn't been off since
    booted = after[0]
    if booted < wake - WAKE_EARLY:
        # Back on long before the alarm: it never reached off and was reset.
        return "hung"
    if booted <= wake + WAKE_LATE:
        return "ok"
    return "late"


def file_digest(path):
    try:
        with open(path, "rb") as fh:
            return hashlib.sha256(fh.read(1024 * 1024)).hexdigest()
    except OSError:
        return ""


def helper_outdated():
    """Whether the timer's root-owned copy is not this version of the file.

    The timer runs that copy, not the plugin's, so after an update it goes on
    running the earlier version until root replaces it.
    """
    return file_digest(ROOT_COPY) != file_digest(os.path.abspath(__file__))


def state():
    now = time.time()
    result = {"set": False, "outdated": False, "days": [None] * 7, "lateNight": LATE_NIGHT, "nextOff": 0, "nextOn": 0, "postponed": "",
              "last": "", "lastWake": 0, "test": "", "error": "", "startUp": start_up_lock()}
    try:
        entries = parse()
    except (ValueError, OSError) as err:
        result["error"] = str(err)[:120]
        entries = []
    if entries:
        result["set"] = True
        result["outdated"] = helper_outdated()
        result["days"] = week(entries)
        inside = current_window(entries, now)
        upcoming = next_window(entries, now)
        if upcoming:
            result["nextOff"], result["nextOn"] = int(upcoming[0]), int(upcoming[1])
        try:
            with open(POSTPONED_FILE, "r", encoding="utf-8") as fh:
                reason = " ".join(fh.read(120).split())
        except OSError:
            reason = ""
        if reason and inside:
            result["postponed"] = reason
            result["nextOn"] = int(inside[1])
    last = read_pair(LAST_FILE)
    test = read_pair(TEST_FILE)
    boots = boot_times() if last or test else []
    result["last"] = wake_result(last, boots)
    if last:
        result["lastWake"] = last[1]
    result["test"] = wake_result(test, boots)
    return result


# ---------- run (root) ----------

def log(message):
    print(message, flush=True)


def plex_token():
    try:
        with open(PREFS, "r", encoding="utf-8", errors="replace") as fh:
            m = re.search(r'PlexOnlineToken="([A-Za-z0-9_-]{8,128})"', fh.read(65536))
    except OSError:
        return ""
    return m.group(1) if m else ""


# ---------- talking to Plex ----------
#
# The sign-in token is as good as the Plex account's password, and anything on
# this computer can listen on a port Plex isn't holding. So the token goes
# only to a listener the Plex service's own account owns, on a connection that
# is checked after it opens and before anything is sent, and an answer that
# points somewhere else is never followed.

class NotPlex(OSError):
    """Port 32400 is answering, but it isn't the Plex service."""


def plex_service():
    """("running" | "stopped" | "unknown", the account the service runs as)."""
    try:
        out = subprocess.run(
            [SYSTEMCTL, "show", PLEX_SERVICE, "--property=LoadState,ActiveState,User"],
            capture_output=True, text=True, timeout=5, check=False,
        ).stdout
    except (OSError, subprocess.TimeoutExpired):
        return "unknown", ""
    props = dict(line.split("=", 1) for line in out.splitlines() if "=" in line)
    active = props.get("ActiveState", "")
    if props.get("LoadState") == "not-found" or active in ("inactive", "failed"):
        return "stopped", ""
    if active == "active":
        return "running", props.get("User", "")
    # Starting, stopping, or systemd didn't say.
    return "unknown", ""


# 127.0.0.1 as the kernel writes it: in the IPv4 table, and in the IPv6 table
# for a listener that takes IPv4 connections too (Plex listens that way).
LOOPBACK = ("0100007F", "0000000000000000FFFF00000100007F")


def tcp_sockets():
    """Every TCP socket here as (local addr, local port, remote addr, remote
    port, state, uid), or None if the kernel's tables can't be read whole."""
    out = []
    for path in PROC_TCP:
        try:
            with open(path, "r", encoding="ascii", errors="replace") as fh:
                text = fh.read(MAX_PROC_TCP + 1)
        except FileNotFoundError:
            continue  # no IPv6 on this computer
        except OSError:
            return None
        if len(text) > MAX_PROC_TCP:
            return None
        for line in text.splitlines()[1:]:
            f = line.split()
            # sl local remote state tx:rx tr:when retrnsmt uid timeout inode ...
            if len(f) < 10:
                continue
            try:
                laddr, lport = f[1].rsplit(":", 1)
                raddr, rport = f[2].rsplit(":", 1)
                out.append((laddr.upper(), int(lport, 16), raddr.upper(), int(rport, 16), f[3], int(f[7])))
            except ValueError:
                return None
    return out


def listener_owners(port=None, sockets=None):
    """The accounts (uids) listening on a TCP port here, or None if unreadable."""
    want = PLEX_PORT if port is None else port
    sockets = tcp_sockets() if sockets is None else sockets
    if sockets is None:
        return None
    return {uid for _, lport, _, _, state, uid in sockets if state == "0A" and lport == want}  # 0A: LISTEN


def peer_owner(our_port, sockets=None):
    """The account (uid) holding the other end of our own connection to Plex's
    port, or None if that one socket can't be picked out.

    A connection is two sockets. Ours is 127.0.0.1:our_port to
    127.0.0.1:32400; the other end is the socket here whose local side is
    127.0.0.1:32400 and whose remote side is 127.0.0.1:our_port. No other
    socket on this computer can have that pair, so its owner is the program
    that will read what we send.
    """
    sockets = tcp_sockets() if sockets is None else sockets
    if sockets is None:
        return None
    owners = [uid for laddr, lport, raddr, rport, state, uid in sockets
              if lport == PLEX_PORT and rport == our_port and state != "0A"
              and laddr in LOOPBACK and raddr in LOOPBACK]
    return owners[0] if len(owners) == 1 else None


def plex_uid():
    """The account the running Plex service uses, or None if it isn't running."""
    state, user = plex_service()
    if state != "running":
        return None
    try:
        # A service with no User= runs as root.
        return pwd.getpwnam(user).pw_uid if user else 0
    except KeyError:
        return None


def peer_is_plex(sock):
    """Whether this open connection ends at the Plex service.

    The service must be running, the socket at the other end of this very
    connection must belong to its account, and so must every listener on the
    port (a second program sharing the port could take the next connection).
    """
    uid = plex_uid()
    if uid is None:
        return False
    try:
        our_port = sock.getsockname()[1]
    except OSError:
        return False
    sockets = tcp_sockets()
    if sockets is None:
        return False
    return peer_owner(our_port, sockets) == uid and listener_owners(sockets=sockets) == {uid}


def plex_request(path, token="", timeout=5, limit=MAX_PLEX_BODY, method="GET"):
    """Ask the Plex server on this computer for a path: (status, body).

    The token is sent only on a connection whose other end is the Plex
    service; otherwise NotPlex is raised and nothing is sent. The check is
    made on the open connection itself, so what was checked is what receives
    the token. Redirects are not followed and no proxy is used: the answer is
    whatever this one connection returns.
    """
    headers = {"Accept": "application/json", "X-Plex-Product": "OmaPlex"}
    conn = http.client.HTTPConnection(PLEX_HOST, PLEX_PORT, timeout=timeout)
    try:
        conn.connect()
        if token:
            if not peer_is_plex(conn.sock):
                raise NotPlex("port %d is not held by Plex" % PLEX_PORT)
            headers["X-Plex-Token"] = token
        conn.request(method, path, headers=headers)
        resp = conn.getresponse()
        body = resp.read(limit + 1)
        if len(body) > limit:
            raise ValueError("response too large")
        return resp.status, body
    finally:
        conn.close()


def someone_watching():
    """True or False, or None when Plex is running but can't be asked."""
    state, _ = plex_service()
    if state == "stopped":
        # systemd says Plex isn't running, so nobody is watching through it.
        return False
    if state != "running":
        return None
    try:
        status, body = plex_request("/status/sessions", plex_token())
        if status != 200:
            return None
        data = json.loads(body.decode("utf-8", "replace"))
    except (OSError, ValueError, http.client.HTTPException):
        return None
    box = data.get("MediaContainer") if isinstance(data, dict) else None
    if not isinstance(box, dict):
        return None
    items = box.get("Metadata") or []
    if not isinstance(items, list):
        return None
    for item in items:
        player = item.get("Player") if isinstance(item, dict) else None
        # A stream left on pause doesn't keep the computer on all night.
        if isinstance(player, dict) and player.get("state") in ("playing", "buffering"):
            return True
    return False


def disk_job_running():
    for name in BUSY_PROGRAMS:
        if subprocess.run(["/usr/bin/pgrep", "-x", name], capture_output=True, check=False).returncode == 0:
            return True
    # btrfs: a balance, device swap or resize shows up here; a scrub runs as
    # its own program for as long as it lasts.
    try:
        for fsid in os.listdir("/sys/fs/btrfs"):
            try:
                with open(f"/sys/fs/btrfs/{fsid}/exclusive_operation", "r", encoding="ascii") as fh:
                    if fh.read(40).strip() not in ("", "none"):
                        return True
            except OSError:
                continue
    except OSError:
        pass
    scrub = subprocess.run(["/usr/bin/pgrep", "-f", "^(/usr/bin/)?btrfs scrub (start|resume)"],
                           capture_output=True, check=False)
    return scrub.returncode == 0


def busy_reason():
    watching = someone_watching()
    if watching:
        return "someone is watching"
    if watching is None:
        # Not knowing isn't the same as nobody: stay on rather than cut a
        # film off.
        return "can't ask Plex whether anyone is watching"
    if disk_job_running():
        return "a disk job is running"
    return ""


def write_file(path, text, mode=0o644):
    os.makedirs(os.path.dirname(path), mode=0o755, exist_ok=True)
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as fh:
        fh.write(text)
    os.chmod(tmp, mode)
    os.replace(tmp, path)


def clear_postponed():
    try:
        os.unlink(POSTPONED_FILE)
    except OSError:
        pass


def run():
    if os.geteuid() != 0:
        print("This runs as root, from OmaPlex's timer.", file=sys.stderr)
        return 1
    try:
        entries = parse()
    except (ValueError, OSError) as err:
        log(f"schedule not usable ({err}); staying on")
        return 1
    waited = False
    while True:
        now = time.time()
        window = current_window(entries, now)
        if not window:
            log("no switch-off is due now; staying on")
            clear_postponed()
            return 0
        wake = int(window[1])
        if wake - now < MIN_OFF_SECONDS:
            log("the switch-on time is here; staying on")
            clear_postponed()
            return 0
        reason = busy_reason()
        if not reason:
            break
        if not waited:
            log(f"switch-off postponed: {reason}")
            waited = True
        write_file(POSTPONED_FILE, reason + "\n")
        time.sleep(RECHECK_SECONDS)
    clear_postponed()
    write_file(LAST_FILE, f"{int(time.time())} {wake}\n")
    log("switching off; back on at " + time.strftime("%a %H:%M", time.localtime(wake)))
    os.execv("/usr/bin/rtcwake", ["rtcwake", "-m", "off", "-t", str(wake)])
    return 1


# ---------- apply (root) ----------

def systemctl(*args):
    return subprocess.run([SYSTEMCTL, *args], capture_output=True, check=False).returncode


def remove_file(path):
    try:
        os.unlink(path)
    except FileNotFoundError:
        pass


def stop_scheduler():
    """Stop the timer, then any scheduler it already started.

    Returns (stopped, was_running): stopped is True only once systemd reports
    the timer inactive and the scheduler exited; was_running says whether a
    scheduler run was under way (due, or waiting for a film to end) when the
    timer was stopped.

    A scheduler can be in the middle of a run for hours, waiting for a film
    to end. It is whatever version started it, so it must have exited before
    the helper is replaced or the timer comes back.
    """
    # Stopping a timer that was never installed reports "not loaded"; any
    # other failure means it may still fire.
    if systemctl("stop", TIMER) not in (0, UNIT_NOT_LOADED) or not timer_stopped():
        return False, False
    # The timer can no longer start a run, so what is running now is all
    # there is to stop.
    was_running = scheduler_running()
    systemctl("stop", SERVICE)
    deadline = time.monotonic() + STOP_WAIT_SECONDS
    while True:
        if scheduler_stopped():
            return timer_stopped(), was_running
        if time.monotonic() >= deadline:
            break
        time.sleep(0.5)
    # It ignored the polite request: end it, then look once more.
    systemctl("kill", "--signal=SIGKILL", SERVICE)
    time.sleep(1)
    return scheduler_stopped() and timer_stopped(), was_running


def unit_properties(unit, names):
    """The named systemd properties of a unit, or None if systemd can't be asked."""
    try:
        result = subprocess.run(
            [SYSTEMCTL, "show", unit, "--property=" + ",".join(names)],
            capture_output=True, text=True, timeout=5, check=False,
        )
    except (OSError, subprocess.TimeoutExpired):
        return None
    if result.returncode:
        return None
    return dict(line.split("=", 1) for line in result.stdout.splitlines() if "=" in line)


def timer_stopped():
    """Whether systemd reports the timer inactive, so it can't start a run."""
    props = unit_properties(TIMER, ("ActiveState",))
    return props is not None and props.get("ActiveState") in ("inactive", "failed")


def scheduler_running():
    """Whether a scheduler run is under way: started, and not yet finished."""
    props = unit_properties(SERVICE, ("ActiveState",))
    return props is not None and props.get("ActiveState") in ("active", "activating", "reloading")


def scheduler_stopped():
    """Whether systemd reports the scheduler service with no process left."""
    props = unit_properties(SERVICE, ("ActiveState", "MainPID"))
    return (props is not None
            and props.get("ActiveState") in ("inactive", "failed")
            and props.get("MainPID", "") == "0")


def install(lines):
    """Write the schedule, this version of the helper, and its timer (root).

    Returns "" when done, or what went wrong. Nothing is replaced until the
    timer and any running scheduler have stopped.
    """
    stopped, was_running = stop_scheduler()
    if not stopped:
        return "the timer or the scheduler that is running now wouldn't stop, so nothing was changed"
    # The timer runs a copy only root can change, never the plugin folder's.
    with open(os.path.abspath(__file__), "r", encoding="utf-8") as fh:
        source = fh.read(1024 * 1024)
    write_file(ROOT_COPY, source, 0o755)
    conf = ["# OmaPlex power schedule. Change it from the OmaPlex panel: Power schedule.",
            "# day  off    on"]
    conf += [f"{DAYS[d]}    {clock(off)}  {clock(on)}" for d, off, on in sorted(lines)]
    write_file(CONF, "\n".join(conf) + "\n")
    write_file(SERVICE_FILE, "\n".join([
        "[Unit]",
        "Description=OmaPlex: switch the computer off on schedule",
        "",
        "[Service]",
        "Type=oneshot",
        f"ExecStart=/usr/bin/python3 -I {ROOT_COPY} run",
        "RuntimeDirectory=omaplex",
        "StateDirectory=omaplex",
        "TimeoutStartSec=infinity",
        "",
    ]))
    # No Persistent=: an off time missed while the computer was off must
    # never switch it off again the moment it starts.
    write_file(TIMER_FILE, "\n".join(
        ["[Unit]", "Description=OmaPlex: power schedule", "", "[Timer]"]
        + [f"OnCalendar={SYSTEMD_DAYS[d]} *-*-* {clock(off)}:00" for d, off, _ in sorted(lines)]
        + ["AccuracySec=1s", "", "[Install]", "WantedBy=timers.target", ""]))
    if systemctl("daemon-reload") or systemctl("enable", TIMER) or systemctl("restart", TIMER):
        return "the timer wouldn't start"
    # A switch-off that was under way (due, or waiting for a film to end)
    # when the scheduler was stopped is handed to this version rather than
    # lost for the night. Saving never starts one that wasn't already running.
    if was_running and current_window(lines_as_entries(lines), time.time()):
        systemctl("start", "--no-block", SERVICE)
    return ""


def lines_as_entries(lines):
    return [(d, off, on) for d, off, on in lines]


def apply(words):
    lines = []
    for slot, word in enumerate(words):
        m = SLOT.match(word)
        if not m:
            print(f"Can't read \"{word[:20]}\".", file=sys.stderr)
            return 1
        if word == "-":
            continue
        off = int(m.group(1)) * 60 + int(m.group(2))
        on = int(m.group(3)) * 60 + int(m.group(4))
        if off == on:
            print("The off and on times are the same.", file=sys.stderr)
            return 1
        weekday = (slot + 1) % 7 if off < LATE_NIGHT else slot
        lines.append((weekday, off, on))
    if os.geteuid() != 0:
        print("Saving the schedule needs your password.", file=sys.stderr)
        return 1

    if not lines:
        stopped, _ = stop_scheduler()
        systemctl("disable", TIMER)
        for path in (TIMER_FILE, SERVICE_FILE, CONF):
            remove_file(path)
        systemctl("daemon-reload")
        if not stopped:
            print("The schedule is off, but the timer or the scheduler that was running wouldn't stop. Restart the computer.", file=sys.stderr)
            return 1
        print("Schedule off")
        return 0

    problem = install(lines)
    if problem:
        print(f"Not saved: {problem}.", file=sys.stderr)
        return 1
    print("Schedule saved")
    return 0


def refresh():
    """Put this version in charge of a schedule an earlier version saved.

    An update to the plugin can't touch the root-owned copy the timer runs,
    so that copy stays as it was. This stops the timer and any scheduler
    already running, confirms it has exited, then replaces the copy and
    rewrites the timer from the saved times, without changing them. If the saved schedule can't
    be read, the timer is switched off rather than left running old code.
    """
    if os.geteuid() != 0:
        print("Updating the schedule needs your password.", file=sys.stderr)
        return 1
    try:
        entries = parse()
    except (ValueError, OSError) as err:
        stopped, _ = stop_scheduler()
        systemctl("disable", TIMER)
        print(f"The saved schedule can't be read ({err}), so it was switched off. Set it again.", file=sys.stderr)
        if not stopped:
            print("The timer or the scheduler that was running wouldn't stop. Restart the computer.", file=sys.stderr)
        return 1
    if not entries:
        stopped, _ = stop_scheduler()
        systemctl("disable", TIMER)
        for path in (TIMER_FILE, SERVICE_FILE):
            remove_file(path)
        systemctl("daemon-reload")
        if not stopped:
            print("The schedule is off, but the timer or the scheduler that was running wouldn't stop. Restart the computer.", file=sys.stderr)
            return 1
        print("Schedule off")
        return 0
    problem = install(entries)
    if problem:
        print(f"Not updated: {problem}.", file=sys.stderr)
        return 1
    print("Schedule updated")
    return 0


def main(argv):
    if len(argv) == 9 and argv[1] == "apply":
        return apply(argv[2:])
    if len(argv) == 2 and argv[1] == "state":
        print(json.dumps(state()))
        return 0
    if len(argv) == 2 and argv[1] == "run":
        return run()
    if len(argv) == 2 and argv[1] == "refresh":
        return refresh()
    print(__doc__.strip(), file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
