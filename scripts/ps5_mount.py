#!/usr/bin/python3 -I
"""Secure backend helper for the dorneles.ps5-mount Omarchy bar plugin."""

import concurrent.futures
import errno
import ipaddress
import json
import os
import re
import secrets
import select
import signal
import socket
import stat
import subprocess
import sys
import time

PLUGIN_ID = "dorneles.ps5-mount"
MAX_CONFIG_BYTES = 65536
MAX_STDIN_BYTES = 16384
MAX_MOUNTINFO_BYTES = 524288
MAX_PROFILES = 16
MAX_CMD_STDOUT = 8192
MAX_CMD_STDERR = 4096
MAX_VFS_META_BYTES = 8192
MAX_VFS_SCAN_FILES = 200
MAX_VFS_SCAN_DEPTH = 6
MAX_DISCOVER_SUBNETS = 2
MAX_DISCOVER_RESULTS = 8

VFS_MODES = ("off", "minimal", "writes", "full")
PS5_SHORTCUTS = (
    ("data", "data"),
    ("usb0", "mnt/usb0"),
    ("usb1", "mnt/usb1"),
    ("ext0", "mnt/ext0"),
    ("ext1", "mnt/ext1"),
    ("app", "user/app"),
)
ALLOWED_SUBPATHS = {rel for _, rel in PS5_SHORTCUTS}

ID_RE = re.compile(r"^[a-z0-9][a-z0-9-]{0,31}$")
HOST_RE = re.compile(
    r"^[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?"
    r"(?:\.[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*$"
)
CTRL_OR_BIDI_RE = re.compile(r"[\x00-\x1f\x7f-\x9f\u202a-\u202e\u2066-\u2069]")
MARKUP_RE = re.compile(r"[<>&]")

BIN_RCLONE = "/usr/bin/rclone"
BIN_FUSERMOUNT3 = "/usr/bin/fusermount3"
BIN_SECRET_TOOL = "/usr/bin/secret-tool"
BIN_XDG_OPEN = "/usr/bin/xdg-open"
BIN_WL_COPY = "/usr/bin/wl-copy"
BIN_OMARCHY_NOTIFY = "/usr/bin/omarchy-notification-send"
BIN_NOTIFY_SEND = "/usr/bin/notify-send"
BIN_OMARCHY_TERMINAL = "/usr/share/omarchy/bin/omarchy-launch-terminal"
BIN_XDG_TERMINAL = "/usr/bin/xdg-terminal-exec"
BIN_IP = "/usr/bin/ip"


class BackendError(Exception):
    def __init__(self, message, code="error", extra=None):
        super().__init__(message)
        self.code = code
        self.extra = extra if isinstance(extra, dict) else {}


def clean_text(value, max_len=240, strip_markup=False):
    text = str(value or "")
    text = CTRL_OR_BIDI_RE.sub("", text)
    if strip_markup:
        text = MARKUP_RE.sub("", text)
    return text.strip()[:max_len]


def home_dir():
    home = os.path.expanduser("~")
    if not home or not home.startswith("/"):
        raise BackendError("Invalid HOME directory", "invalid_env")
    return os.path.normpath(home)


def open_dir_chain(anchor_path, parts, create=True, secure_last=True):
    """Walk from anchor_path using held dirfds (no symlink traversal)."""
    fd = os.open(anchor_path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC)
    try:
        st = os.fstat(fd)
        if not stat.S_ISDIR(st.st_mode) or st.st_uid != os.geteuid():
            raise BackendError("Untrusted anchor directory", "untrusted_dir")
        for idx, name in enumerate(parts):
            if not name or name in (".", "..") or "/" in name or "\x00" in name:
                raise BackendError(f"Invalid directory segment: {name}", "invalid_path")
            try:
                nfd = os.open(
                    name,
                    os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC,
                    dir_fd=fd,
                )
            except FileNotFoundError:
                if not create:
                    raise
                os.mkdir(name, 0o700, dir_fd=fd)
                nfd = os.open(
                    name,
                    os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC,
                    dir_fd=fd,
                )
            os.close(fd)
            fd = nfd
            st = os.fstat(fd)
            if not stat.S_ISDIR(st.st_mode) or st.st_uid != os.geteuid():
                raise BackendError(f"Untrusted directory component: {name}", "untrusted_dir")
            if secure_last and idx == len(parts) - 1 and (st.st_mode & 0o077):
                os.fchmod(fd, 0o700)
        return fd
    except BaseException:
        os.close(fd)
        raise


def repair_private_dir(dirfd):
    """Ensure 0700 on directory, remove non-regular entries, and 0600 regular files."""
    st = os.fstat(dirfd)
    if not stat.S_ISDIR(st.st_mode) or st.st_uid != os.geteuid():
        raise BackendError("Untrusted private directory", "untrusted_dir")
    os.fchmod(dirfd, 0o700)
    with os.scandir(dirfd) as entries:
        for entry in entries:
            if entry.name in (".", ".."):
                continue
            try:
                lst = os.lstat(entry.name, dir_fd=dirfd)
            except FileNotFoundError:
                continue
            if not stat.S_ISREG(lst.st_mode) or lst.st_uid != os.geteuid() or lst.st_nlink != 1:
                if stat.S_ISDIR(lst.st_mode):
                    # Refuse to walk arbitrary nested trees; only remove if empty
                    try:
                        os.rmdir(entry.name, dir_fd=dirfd)
                    except OSError:
                        pass
                else:
                    try:
                        os.unlink(entry.name, dir_fd=dirfd)
                    except OSError:
                        pass
                continue
            try:
                ffd = os.open(
                    entry.name,
                    os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC,
                    dir_fd=dirfd,
                )
            except OSError:
                continue
            try:
                fst = os.fstat(ffd)
                if stat.S_ISREG(fst.st_mode) and fst.st_uid == os.geteuid():
                    if fst.st_mode & 0o177:
                        os.fchmod(ffd, 0o600)
            finally:
                os.close(ffd)


def open_state_dir(create=True):
    dirfd = open_dir_chain(
        home_dir(),
        [".local", "state", PLUGIN_ID],
        create=create,
        secure_last=create,
    )
    try:
        if create:
            repair_private_dir(dirfd)
        return dirfd
    except BaseException:
        os.close(dirfd)
        raise


def open_runtime_dir():
    runtime_root = os.environ.get("XDG_RUNTIME_DIR", "")
    if not runtime_root or not runtime_root.startswith("/"):
        raise BackendError("XDG_RUNTIME_DIR is not set", "invalid_env")
    dirfd = open_dir_chain(runtime_root, [PLUGIN_ID], create=True, secure_last=True)
    try:
        repair_private_dir(dirfd)
        return dirfd
    except BaseException:
        os.close(dirfd)
        raise


def read_bounded_fd(dirfd, name, max_bytes=MAX_CONFIG_BYTES, require_private=False):
    flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC
    try:
        fd = os.open(name, flags, dir_fd=dirfd)
    except FileNotFoundError:
        return None
    except OSError as exc:
        if exc.errno == errno.ELOOP:
            raise BackendError("Refusing symlinked file", "unsafe_file")
        raise
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_uid != os.geteuid() or st.st_nlink != 1:
            raise BackendError("Refusing unsafe file", "unsafe_file")
        if require_private and (st.st_mode & 0o077):
            raise BackendError("Refusing file with permissive mode", "unsafe_file")
        if st.st_size > max_bytes:
            raise BackendError("File exceeds size limit", "oversized_file")
        os.set_blocking(fd, True)
        chunks = []
        total = 0
        while total <= max_bytes:
            chunk = os.read(fd, min(65536, max_bytes + 1 - total))
            if not chunk:
                break
            chunks.append(chunk)
            total += len(chunk)
        if total > max_bytes:
            raise BackendError("File grew past size limit", "oversized_file")
        return b"".join(chunks)
    finally:
        os.close(fd)


def read_bounded_path(path, max_bytes=MAX_MOUNTINFO_BYTES):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC)
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            raise BackendError("Refusing non-regular file", "unsafe_file")
        os.set_blocking(fd, True)
        chunks = []
        total = 0
        while total <= max_bytes:
            chunk = os.read(fd, min(65536, max_bytes + 1 - total))
            if not chunk:
                break
            chunks.append(chunk)
            total += len(chunk)
        if total > max_bytes:
            raise BackendError("Proc file exceeds size limit", "oversized_file")
        return b"".join(chunks)
    finally:
        os.close(fd)


def write_atomic(dirfd, name, data: bytes):
    if len(data) > MAX_CONFIG_BYTES:
        raise BackendError("Payload exceeds limit", "oversized_payload")
    tmp = f".{name}.{secrets.token_hex(8)}.tmp"
    fd = os.open(
        tmp,
        os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC,
        0o600,
        dir_fd=dirfd,
    )
    try:
        os.fchmod(fd, 0o600)
        view = memoryview(data)
        while view:
            written = os.write(fd, view)
            view = view[written:]
        os.fsync(fd)
        os.rename(tmp, name, src_dir_fd=dirfd, dst_dir_fd=dirfd)
        os.fsync(dirfd)
    except BaseException:
        try:
            os.unlink(tmp, dir_fd=dirfd)
        except OSError:
            pass
        raise
    finally:
        os.close(fd)


def unlink_if_regular(dirfd, name):
    try:
        lst = os.lstat(name, dir_fd=dirfd)
    except FileNotFoundError:
        return
    if stat.S_ISREG(lst.st_mode) and lst.st_uid == os.geteuid():
        try:
            os.unlink(name, dir_fd=dirfd)
        except FileNotFoundError:
            pass


def terminate_pgroup(proc):
    try:
        pgid = os.getpgid(proc.pid)
    except OSError:
        pgid = None
    if pgid is not None:
        try:
            os.killpg(pgid, signal.SIGTERM)
        except OSError:
            pass
    else:
        try:
            proc.terminate()
        except OSError:
            pass
    deadline = time.monotonic() + 1.5
    while time.monotonic() < deadline:
        rc = proc.poll()
        if rc is not None:
            return rc
        time.sleep(0.05)
    if pgid is not None:
        try:
            os.killpg(pgid, signal.SIGKILL)
        except OSError:
            pass
    else:
        try:
            proc.kill()
        except OSError:
            pass
    try:
        return proc.wait(timeout=2.0)
    except subprocess.TimeoutExpired:
        return -9


def run_bounded(
    argv,
    stdin_bytes=None,
    timeout_sec=15.0,
    max_stdout=MAX_CMD_STDOUT,
    max_stderr=MAX_CMD_STDERR,
):
    """Run a fixed argv in its own session with monotonic deadline and byte ceilings."""
    proc = subprocess.Popen(
        argv,
        stdin=subprocess.PIPE if stdin_bytes is not None else subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        start_new_session=True,
        close_fds=True,
    )
    if stdin_bytes is not None:
        try:
            if stdin_bytes:
                proc.stdin.write(stdin_bytes)
                proc.stdin.flush()
        except BrokenPipeError:
            pass
        finally:
            try:
                proc.stdin.close()
            except OSError:
                pass

    os.set_blocking(proc.stdout.fileno(), False)
    os.set_blocking(proc.stderr.fileno(), False)

    out_buf = bytearray()
    err_buf = bytearray()
    open_fds = {proc.stdout.fileno(): "out", proc.stderr.fileno(): "err"}
    deadline = time.monotonic() + timeout_sec
    timed_out = False
    overflow = False

    try:
        while open_fds:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                timed_out = True
                break
            rlist, _, _ = select.select(list(open_fds.keys()), [], [], min(0.25, remaining))
            for fd in rlist:
                kind = open_fds.get(fd)
                if not kind:
                    continue
                try:
                    chunk = os.read(fd, 4096)
                except BlockingIOError:
                    continue
                if not chunk:
                    open_fds.pop(fd, None)
                    continue
                if kind == "out":
                    if len(out_buf) + len(chunk) > max_stdout:
                        overflow = True
                        break
                    out_buf.extend(chunk)
                else:
                    if len(err_buf) + len(chunk) > max_stderr:
                        err_buf.extend(chunk[: max(0, max_stderr - len(err_buf))])
                    else:
                        err_buf.extend(chunk)
            if overflow:
                break

        if timed_out or overflow:
            terminate_pgroup(proc)
            if timed_out:
                raise BackendError("Command timed out", "timeout")
            raise BackendError("Command output exceeded limit", "overflow")

        remaining = max(0.1, deadline - time.monotonic())
        try:
            rc = proc.wait(timeout=remaining)
        except subprocess.TimeoutExpired:
            terminate_pgroup(proc)
            raise BackendError("Command timed out waiting for exit", "timeout")
        return rc, bytes(out_buf), bytes(err_buf)
    finally:
        for stream in (proc.stdout, proc.stderr):
            try:
                stream.close()
            except OSError:
                pass


def validate_host(raw_host):
    host = clean_text(raw_host, 253)
    if not host or CTRL_OR_BIDI_RE.search(host):
        raise BackendError("Invalid host address", "invalid_host")
    candidate = host[1:-1] if host.startswith("[") and host.endswith("]") else host
    try:
        ipaddress.ip_address(candidate)
        return candidate
    except ValueError:
        pass
    if host.startswith("-") or len(host) > 253 or not HOST_RE.fullmatch(host):
        raise BackendError("Invalid host or IP address", "invalid_host")
    return host


def validate_port(raw_port):
    if isinstance(raw_port, bool):
        raise BackendError("Invalid port", "invalid_port")
    try:
        port = int(raw_port)
    except (TypeError, ValueError):
        raise BackendError("Invalid port", "invalid_port")
    if port < 1 or port > 65535:
        raise BackendError("Port must be between 1 and 65535", "invalid_port")
    return port


def normalize_mount_path(raw_path):
    """Validate mount path is strictly inside $HOME with no traversal or symlinks."""
    raw_input = str(raw_path or "")
    if CTRL_OR_BIDI_RE.search(raw_input):
        raise BackendError("Mount path contains invalid control characters", "invalid_path")
    raw = raw_input.strip()
    if not raw or len(raw) > 256:
        raise BackendError("Invalid mount path", "invalid_path")
    home = home_dir()
    if raw == "~":
        raise BackendError("Mount path cannot be HOME root", "invalid_path")
    if raw.startswith("~/"):
        rel = raw[2:]
    elif raw.startswith(home + "/"):
        rel = raw[len(home) + 1 :]
    else:
        raise BackendError("Mount path must be a subfolder inside HOME (~/)", "invalid_path")

    parts = [p for p in rel.split("/") if p]
    if not parts or any(p in (".", "..") for p in parts):
        raise BackendError("Invalid mount path segments", "invalid_path")
    if len(parts) > 8:
        raise BackendError("Mount path depth too deep", "invalid_path")

    # Verify any existing prefix components under $HOME are not symlinks
    cur = home
    for part in parts:
        cur = os.path.join(cur, part)
        try:
            lst = os.lstat(cur)
        except FileNotFoundError:
            continue
        if stat.S_ISLNK(lst.st_mode):
            raise BackendError("Mount path must not contain symlinks", "invalid_path")
        if not stat.S_ISDIR(lst.st_mode):
            raise BackendError("Mount path target is not a directory", "invalid_path")
        if lst.st_uid != os.geteuid():
            raise BackendError("Mount path is not owned by current user", "invalid_path")

    abs_path = os.path.join(home, *parts)
    display_path = "~/" + "/".join(parts)
    return abs_path, display_path


def validate_profile_id(raw_id):
    pid = str(raw_id or "").strip()
    if not ID_RE.fullmatch(pid):
        raise BackendError("Invalid profile identifier", "invalid_id")
    return pid


def validate_profile_payload(data, existing_profile=None):
    if not isinstance(data, dict):
        raise BackendError("Profile payload must be an object", "invalid_payload")
    name = clean_text(data.get("name", ""), 48, strip_markup=True)
    if not name:
        raise BackendError("Profile name is required", "invalid_name")
    host = validate_host(data.get("host", ""))
    port = validate_port(data.get("port", 1337))
    abs_path, display_path = normalize_mount_path(data.get("mountPath", "~/ps5"))
    username = clean_text(data.get("username", "anonymous"), 64)
    if not username:
        username = "anonymous"
    vfs_mode = str(data.get("vfsCacheMode", "writes")).strip()
    if vfs_mode not in VFS_MODES:
        raise BackendError("Invalid VFS cache mode", "invalid_vfs")
    auto_open = bool(data.get("autoOpen", False))
    auto_mount = bool(data.get("autoMount", False))
    notify = bool(data.get("notify", True))

    raw_id = data.get("id")
    if raw_id:
        pid = validate_profile_id(raw_id)
    elif existing_profile:
        pid = existing_profile["id"]
    else:
        pid = "ps5-" + secrets.token_hex(4)

    has_custom_password = bool(
        existing_profile.get("hasCustomPassword", False) if existing_profile else False
    )
    password_provided = "password" in data and isinstance(data["password"], str)
    new_password = data["password"] if password_provided else ""
    if len(new_password) > 128 or CTRL_OR_BIDI_RE.search(new_password):
        raise BackendError("Invalid password characters or length", "invalid_password")

    if bool(data.get("clearPassword", False)):
        has_custom_password = False
        new_password = ""
    elif new_password != "":
        has_custom_password = username != "anonymous" or new_password != "anonymous"

    profile = {
        "id": pid,
        "name": name,
        "host": host,
        "port": port,
        "mountPath": display_path,
        "username": username,
        "vfsCacheMode": vfs_mode,
        "autoOpen": auto_open,
        "autoMount": auto_mount,
        "notify": notify,
        "hasCustomPassword": has_custom_password,
    }
    return profile, abs_path, new_password, bool(data.get("clearPassword", False))


def default_config():
    return {
        "version": 1,
        "activeProfileId": "",
        "profiles": [],
    }


def load_config():
    try:
        dirfd = open_state_dir(create=False)
    except FileNotFoundError:
        return default_config(), False
    try:
        raw = read_bounded_fd(dirfd, "config.json", MAX_CONFIG_BYTES, require_private=True)
    finally:
        os.close(dirfd)
    if raw is None:
        return default_config(), False
    try:
        parsed = json.loads(raw.decode("utf-8", "strict"))
    except (UnicodeDecodeError, json.JSONDecodeError):
        raise BackendError("Corrupted config.json", "corrupt_config")
    if not isinstance(parsed, dict) or parsed.get("version") != 1:
        raise BackendError("Unsupported config.json schema", "corrupt_config")
    raw_profiles = parsed.get("profiles")
    if not isinstance(raw_profiles, list) or len(raw_profiles) > MAX_PROFILES:
        raise BackendError("Invalid profiles list in config.json", "corrupt_config")

    profiles = []
    seen_ids = set()
    for item in raw_profiles:
        profile, _, _, _ = validate_profile_payload(item, existing_profile=item if isinstance(item, dict) else None)
        if profile["id"] in seen_ids:
            continue
        seen_ids.add(profile["id"])
        profiles.append(profile)

    active_id = str(parsed.get("activeProfileId", "") or "")
    if active_id and active_id not in seen_ids:
        active_id = profiles[0]["id"] if profiles else ""
    elif not active_id and profiles:
        active_id = profiles[0]["id"]

    return {
        "version": 1,
        "activeProfileId": active_id,
        "profiles": profiles,
    }, len(profiles) > 0


def save_config(cfg):
    payload = json.dumps(cfg, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
    dirfd = open_state_dir()
    try:
        write_atomic(dirfd, "config.json", payload)
    finally:
        os.close(dirfd)


def unescape_mountinfo_path(raw):
    def repl(match):
        return chr(int(match.group(1), 8))

    return re.sub(r"\\([0-7]{3})", repl, raw)


def read_rclone_mounts():
    """Return a set of canonical mountpoint paths currently mounted as fuse.rclone."""
    data = read_bounded_path("/proc/self/mountinfo", MAX_MOUNTINFO_BYTES)
    mounts = set()
    for line in data.decode("utf-8", "replace").splitlines():
        parts = line.split(" - ", 1)
        if len(parts) != 2:
            continue
        left = parts[0].split(" ")
        right = parts[1].split(" ")
        if len(left) < 5 or len(right) < 1:
            continue
        fstype = right[0]
        if fstype != "fuse.rclone":
            continue
        mount_point = unescape_mountinfo_path(left[4])
        mounts.add(os.path.normpath(mount_point))
    return mounts


def open_vfs_cache_dir(profile_id, create=True):
    pid = validate_profile_id(profile_id)
    dirfd = open_dir_chain(
        home_dir(),
        [".cache", PLUGIN_ID, "vfs", pid],
        create=create,
        secure_last=create,
    )
    return dirfd


def count_dirty_vfs_files(profile_id):
    """Count dirty entries under rclone's private vfsMeta cache using bounded O_NOFOLLOW walks."""
    pid = validate_profile_id(profile_id)
    try:
        root_fd = open_dir_chain(
            home_dir(),
            [".cache", PLUGIN_ID, "vfs", pid, "vfsMeta"],
            create=False,
            secure_last=False,
        )
    except FileNotFoundError:
        return 0
    except BackendError:
        return 0

    dirty_count = 0
    scanned_files = 0
    stack = [(root_fd, 0)]
    try:
        while stack:
            dirfd, depth = stack.pop()
            try:
                with os.scandir(dirfd) as entries:
                    for entry in entries:
                        if entry.name in (".", ".."):
                            continue
                        try:
                            lst = os.lstat(entry.name, dir_fd=dirfd)
                        except OSError:
                            continue
                        if stat.S_ISLNK(lst.st_mode) or lst.st_uid != os.geteuid():
                            continue
                        if stat.S_ISDIR(lst.st_mode):
                            if depth < MAX_VFS_SCAN_DEPTH and len(stack) < 64:
                                try:
                                    sub_fd = os.open(
                                        entry.name,
                                        os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC,
                                        dir_fd=dirfd,
                                    )
                                except OSError:
                                    continue
                                stack.append((sub_fd, depth + 1))
                        elif stat.S_ISREG(lst.st_mode):
                            scanned_files += 1
                            if scanned_files > MAX_VFS_SCAN_FILES:
                                return dirty_count
                            try:
                                raw = read_bounded_fd(dirfd, entry.name, MAX_VFS_META_BYTES)
                            except (BackendError, OSError):
                                continue
                            if not raw:
                                continue
                            try:
                                meta = json.loads(raw.decode("utf-8", "strict"))
                            except (UnicodeDecodeError, json.JSONDecodeError):
                                continue
                            if isinstance(meta, dict) and meta.get("Dirty") is True:
                                dirty_count += 1
            finally:
                os.close(dirfd)
    finally:
        while stack:
            leftover_fd, _ = stack.pop()
            try:
                os.close(leftover_fd)
            except OSError:
                pass
    return dirty_count


def check_dependencies():
    bins = {
        "rclone": os.path.isfile(BIN_RCLONE) and os.access(BIN_RCLONE, os.X_OK),
        "fusermount3": os.path.isfile(BIN_FUSERMOUNT3) and os.access(BIN_FUSERMOUNT3, os.X_OK),
        "secretTool": os.path.isfile(BIN_SECRET_TOOL) and os.access(BIN_SECRET_TOOL, os.X_OK),
        "xdgOpen": os.path.isfile(BIN_XDG_OPEN) and os.access(BIN_XDG_OPEN, os.X_OK),
        "wlCopy": os.path.isfile(BIN_WL_COPY) and os.access(BIN_WL_COPY, os.X_OK),
        "terminal": (
            (os.path.isfile(BIN_OMARCHY_TERMINAL) and os.access(BIN_OMARCHY_TERMINAL, os.X_OK))
            or (os.path.isfile(BIN_XDG_TERMINAL) and os.access(BIN_XDG_TERMINAL, os.X_OK))
        ),
    }
    missing = [name for name in ("rclone", "fusermount3") if not bins[name]]
    return bins, missing


def list_mounted_shortcuts(abs_path):
    shortcuts = []
    for label, rel in PS5_SHORTCUTS:
        target = os.path.normpath(os.path.join(abs_path, rel))
        if not target.startswith(abs_path + os.sep):
            continue
        try:
            if os.path.isdir(target) and not os.path.islink(target):
                shortcuts.append({"label": label, "subpath": rel})
        except OSError:
            continue
    return shortcuts


def build_status_payload(extra=None):
    cfg, configured = load_config()
    mounts = read_rclone_mounts()
    bins, missing = check_dependencies()

    mounted_profile = None
    mounted_profile_id = ""
    mounted_path = ""
    mounted_abs_path = ""
    enriched = []
    for p in cfg["profiles"]:
        abs_path, display_path = normalize_mount_path(p["mountPath"])
        is_mounted = abs_path in mounts
        if is_mounted and mounted_profile is None:
            mounted_profile = p
            mounted_profile_id = p["id"]
            mounted_path = display_path
            mounted_abs_path = abs_path
        item = dict(p)
        item["absMountPath"] = abs_path
        item["mounted"] = is_mounted
        enriched.append(item)

    remote_reachable = True
    vfs_pending = 0
    mounted_shortcuts = []
    if mounted_profile is not None:
        remote_reachable, _, _ = tcp_probe(
            mounted_profile["host"], mounted_profile["port"], timeout_sec=1.2
        )
        vfs_pending = count_dirty_vfs_files(mounted_profile["id"])
        if remote_reachable:
            mounted_shortcuts = list_mounted_shortcuts(mounted_abs_path)

    payload = {
        "ok": True,
        "configured": configured,
        "activeProfileId": cfg["activeProfileId"],
        "profiles": enriched,
        "mounted": mounted_profile_id != "",
        "mountedProfileId": mounted_profile_id,
        "mountedPath": mounted_path,
        "remoteReachable": remote_reachable,
        "vfsPendingWrites": vfs_pending,
        "mountedShortcuts": mounted_shortcuts,
        "dependencies": bins,
        "missingDeps": missing,
    }
    if extra:
        payload.update(extra)
    return payload


def read_stdin_json(required=False):
    raw = sys.stdin.buffer.read(MAX_STDIN_BYTES + 1)
    if len(raw) > MAX_STDIN_BYTES:
        raise BackendError("Input JSON exceeds limit", "oversized_input")
    text = raw.decode("utf-8", "strict").strip()
    if not text:
        if required:
            raise BackendError("Missing JSON input", "missing_input")
        return {}
    try:
        obj = json.loads(text)
    except json.JSONDecodeError:
        raise BackendError("Invalid JSON input", "invalid_json")
    if not isinstance(obj, dict):
        raise BackendError("JSON input must be an object", "invalid_json")
    return obj


def keyring_store(profile_id, password):
    if not (os.path.isfile(BIN_SECRET_TOOL) and os.access(BIN_SECRET_TOOL, os.X_OK)):
        raise BackendError("secret-tool is required to store custom FTP passwords", "missing_secret_tool")
    rc, _, err = run_bounded(
        [
            BIN_SECRET_TOOL,
            "store",
            "--label=PS5 Mount FTP",
            "service",
            PLUGIN_ID,
            "profile",
            profile_id,
        ],
        stdin_bytes=password.encode("utf-8"),
        timeout_sec=5.0,
    )
    if rc != 0:
        raise BackendError(clean_text(err.decode("utf-8", "replace"), 120) or "Failed to store password in keyring", "keyring_error")


def keyring_lookup(profile_id):
    if not (os.path.isfile(BIN_SECRET_TOOL) and os.access(BIN_SECRET_TOOL, os.X_OK)):
        raise BackendError("secret-tool is required to read custom FTP passwords", "missing_secret_tool")
    rc, out, _ = run_bounded(
        [BIN_SECRET_TOOL, "lookup", "service", PLUGIN_ID, "profile", profile_id],
        timeout_sec=5.0,
        max_stdout=512,
    )
    if rc != 0:
        raise BackendError("FTP password not found in keyring", "keyring_missing")
    return out.decode("utf-8", "strict").rstrip("\r\n")


def keyring_clear(profile_id):
    if not (os.path.isfile(BIN_SECRET_TOOL) and os.access(BIN_SECRET_TOOL, os.X_OK)):
        return
    run_bounded(
        [BIN_SECRET_TOOL, "clear", "service", PLUGIN_ID, "profile", profile_id],
        timeout_sec=5.0,
    )


def obscure_password(password):
    rc, out, err = run_bounded(
        [BIN_RCLONE, "obscure", "-"],
        stdin_bytes=(password + "\n").encode("utf-8"),
        timeout_sec=5.0,
        max_stdout=1024,
    )
    if rc != 0:
        raise BackendError(clean_text(err.decode("utf-8", "replace"), 120) or "Failed to obscure FTP password", "rclone_error")
    obscured = out.decode("utf-8", "strict").strip()
    if not obscured or "\n" in obscured or "\r" in obscured:
        raise BackendError("Unexpected output from rclone obscure", "rclone_error")
    return obscured


def tcp_probe(host, port, timeout_sec=2.5):
    t0 = time.monotonic()
    try:
        with socket.create_connection((host, port), timeout=timeout_sec):
            latency_ms = max(1, int(round((time.monotonic() - t0) * 1000)))
            return True, latency_ms, ""
    except OSError as exc:
        return False, 0, clean_text(str(exc), 120, strip_markup=True)


def find_profile(cfg, profile_id=None):
    target_id = validate_profile_id(profile_id) if profile_id else cfg["activeProfileId"]
    for p in cfg["profiles"]:
        if p["id"] == target_id:
            return p
    raise BackendError("Profile not found", "not_found")


def handle_profile_save(payload):
    cfg, _ = load_config()
    raw_id = payload.get("id")
    existing = None
    existing_idx = -1
    if raw_id:
        pid = validate_profile_id(raw_id)
        for idx, item in enumerate(cfg["profiles"]):
            if item["id"] == pid:
                existing = item
                existing_idx = idx
                break
        if existing is None:
            raise BackendError("Profile to update was not found", "not_found")
    elif len(cfg["profiles"]) >= MAX_PROFILES:
        raise BackendError(f"Maximum of {MAX_PROFILES} profiles reached", "too_many_profiles")

    profile, abs_path, new_password, clear_pw = validate_profile_payload(payload, existing_profile=existing)
    mounts = read_rclone_mounts()
    if existing is not None:
        old_abs, _ = normalize_mount_path(existing["mountPath"])
        if old_abs in mounts and (
            old_abs != abs_path
            or existing["host"] != profile["host"]
            or existing["port"] != profile["port"]
            or existing["username"] != profile["username"]
            or existing["vfsCacheMode"] != profile["vfsCacheMode"]
        ):
            raise BackendError("Unmount this profile before changing its connection or folder settings", "mounted_busy")

    if clear_pw:
        keyring_clear(profile["id"])
    elif new_password != "":
        if profile["hasCustomPassword"]:
            keyring_store(profile["id"], new_password)
        else:
            keyring_clear(profile["id"])

    if existing_idx >= 0:
        cfg["profiles"][existing_idx] = profile
    else:
        cfg["profiles"].append(profile)
    cfg["activeProfileId"] = profile["id"]
    save_config(cfg)
    return build_status_payload({"savedProfileId": profile["id"]})


def handle_profile_select(payload):
    cfg, _ = load_config()
    pid = validate_profile_id(payload.get("id"))
    target = find_profile(cfg, pid)
    mounts = read_rclone_mounts()
    for p in cfg["profiles"]:
        p_abs, _ = normalize_mount_path(p["mountPath"])
        if p_abs in mounts and p["id"] != target["id"]:
            raise BackendError(f"Unmount {p['name']} before switching profiles", "mounted_other")
    cfg["activeProfileId"] = target["id"]
    save_config(cfg)
    return build_status_payload()


def handle_profile_delete(payload):
    cfg, _ = load_config()
    pid = validate_profile_id(payload.get("id"))
    target = find_profile(cfg, pid)
    abs_path, _ = normalize_mount_path(target["mountPath"])
    if abs_path in read_rclone_mounts():
        raise BackendError("Unmount this profile before deleting it", "mounted_busy")
    cfg["profiles"] = [p for p in cfg["profiles"] if p["id"] != pid]
    if cfg["activeProfileId"] == pid:
        cfg["activeProfileId"] = cfg["profiles"][0]["id"] if cfg["profiles"] else ""
    keyring_clear(pid)
    save_config(cfg)
    return build_status_payload()


def handle_probe(payload):
    if "host" in payload:
        host = validate_host(payload.get("host"))
        port = validate_port(payload.get("port", 1337))
    else:
        cfg, _ = load_config()
        p = find_profile(cfg, payload.get("id"))
        host = p["host"]
        port = p["port"]
    reachable, latency_ms, err = tcp_probe(host, port, timeout_sec=2.5)
    return {
        "ok": True,
        "reachable": reachable,
        "latencyMs": latency_ms,
        "host": host,
        "port": port,
        "error": err,
    }


def ensure_mount_dir_empty(abs_path):
    home = home_dir()
    rel_parts = os.path.relpath(abs_path, home).split(os.sep)
    dirfd = open_dir_chain(home, rel_parts, create=True, secure_last=False)
    try:
        with os.scandir(dirfd) as it:
            for _ in it:
                raise BackendError(f"Local folder {abs_path} is not empty", "non_empty_dir")
    finally:
        os.close(dirfd)


def spawn_detached(argv):
    subprocess.Popen(
        argv,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        start_new_session=True,
        close_fds=True,
    )


def handle_mount(payload):
    _, missing = check_dependencies()
    if missing:
        raise BackendError(f"Missing dependencies: {', '.join(missing)}", "missing_deps")
    cfg, _ = load_config()
    profile = find_profile(cfg, payload.get("id"))
    abs_path, display_path = normalize_mount_path(profile["mountPath"])

    mounts = read_rclone_mounts()
    if abs_path in mounts:
        return build_status_payload({"alreadyMounted": True})

    reachable, _, _ = tcp_probe(profile["host"], profile["port"], timeout_sec=2.5)
    if not reachable:
        raise BackendError(
            f"PS5 offline or FTP server inactive at {profile['host']}:{profile['port']}",
            "unreachable",
        )

    ensure_mount_dir_empty(abs_path)

    cache_fd = open_vfs_cache_dir(profile["id"], create=True)
    os.close(cache_fd)
    cache_dir = os.path.join(home_dir(), ".cache", PLUGIN_ID, "vfs", profile["id"])

    password = keyring_lookup(profile["id"]) if profile.get("hasCustomPassword") else "anonymous"
    obscured = obscure_password(password)

    conf_lines = [
        "[ps5]",
        "type = ftp",
        f"host = {profile['host']}",
        f"port = {profile['port']}",
        f"user = {profile['username']}",
        f"pass = {obscured}",
        "concurrency = 4",
        "",
    ]
    conf_bytes = "\n".join(conf_lines).encode("utf-8")
    conf_name = f"rclone-{profile['id']}.conf"

    rt_fd = open_runtime_dir()
    try:
        write_atomic(rt_fd, conf_name, conf_bytes)
        runtime_root = os.environ["XDG_RUNTIME_DIR"]
        conf_path = os.path.join(runtime_root, PLUGIN_ID, conf_name)

        cmd = [
            BIN_RCLONE,
            "mount",
            "ps5:",
            abs_path,
            "--config",
            conf_path,
            "--cache-dir",
            cache_dir,
            "--vfs-cache-mode",
            profile["vfsCacheMode"],
            "--vfs-write-back",
            "2s",
            "--daemon",
            "--daemon-wait",
            "10s",
        ]
        rc, _, err = run_bounded(cmd, timeout_sec=18.0)
        if rc != 0:
            unlink_if_regular(rt_fd, conf_name)
            msg = clean_text(err.decode("utf-8", "replace"), 180, strip_markup=True)
            raise BackendError(msg or "rclone mount failed", "mount_failed")

        # Confirm mount appears in kernel mountinfo
        mounted = False
        deadline = time.monotonic() + 3.0
        while time.monotonic() < deadline:
            if abs_path in read_rclone_mounts():
                mounted = True
                break
            time.sleep(0.1)

        if not mounted:
            unlink_if_regular(rt_fd, conf_name)
            raise BackendError("rclone exited without establishing FUSE mount", "mount_failed")
    finally:
        os.close(rt_fd)

    if profile.get("autoOpen") and os.path.isfile(BIN_XDG_OPEN) and os.access(BIN_XDG_OPEN, os.X_OK):
        spawn_detached([BIN_XDG_OPEN, "--", abs_path])

    return build_status_payload({"mountedNow": True, "mountedPath": display_path})


def handle_unmount(payload):
    _, missing = check_dependencies()
    if "fusermount3" in missing:
        raise BackendError("Missing dependency: fusermount3", "missing_deps")
    cfg, _ = load_config()
    profile = find_profile(cfg, payload.get("id"))
    abs_path, _ = normalize_mount_path(profile["mountPath"])
    force = bool(payload.get("force", False))

    conf_name = f"rclone-{profile['id']}.conf"
    mounts = read_rclone_mounts()
    if abs_path not in mounts:
        rt_fd = open_runtime_dir()
        try:
            unlink_if_regular(rt_fd, conf_name)
        finally:
            os.close(rt_fd)
        return build_status_payload({"alreadyUnmounted": True})

    if not force:
        pending_writes = count_dirty_vfs_files(profile["id"])
        if pending_writes > 0:
            raise BackendError(
                f"{pending_writes} VFS write(s) still syncing",
                "vfs_pending",
                {"pendingWrites": pending_writes},
            )

    flags = "-uz" if force else "-u"
    rc, _, err = run_bounded([BIN_FUSERMOUNT3, flags, "--", abs_path], timeout_sec=15.0)
    if rc != 0:
        err_msg = clean_text(err.decode("utf-8", "replace"), 180, strip_markup=True)
        if not force and ("busy" in err_msg.lower() or "in use" in err_msg.lower()):
            raise BackendError(err_msg or "Mount point is busy", "busy")
        raise BackendError(err_msg or "fusermount3 failed", "unmount_failed")

    # Wait briefly for kernel mountinfo to clear after VFS flush
    deadline = time.monotonic() + 5.0
    while time.monotonic() < deadline:
        if abs_path not in read_rclone_mounts():
            break
        time.sleep(0.1)

    if abs_path in read_rclone_mounts() and not force:
        raise BackendError("Mount point is still busy", "busy")

    rt_fd = open_runtime_dir()
    try:
        unlink_if_regular(rt_fd, conf_name)
    finally:
        os.close(rt_fd)

    return build_status_payload({"unmountedNow": True})


def resolve_allowed_subpath(abs_path, raw_subpath):
    sub = str(raw_subpath or "").strip()
    if not sub:
        return abs_path
    if sub not in ALLOWED_SUBPATHS:
        raise BackendError("Invalid PS5 subfolder shortcut", "invalid_subpath")
    target = os.path.normpath(os.path.join(abs_path, sub))
    if not target.startswith(abs_path + os.sep):
        raise BackendError("Invalid PS5 subfolder path", "invalid_subpath")
    return target


def handle_open_folder(payload):
    cfg, _ = load_config()
    profile = find_profile(cfg, payload.get("id"))
    abs_path, _ = normalize_mount_path(profile["mountPath"])
    target = resolve_allowed_subpath(abs_path, payload.get("subpath", ""))
    if not os.path.isdir(target):
        raise BackendError("Target folder does not exist", "missing_folder")
    if not (os.path.isfile(BIN_XDG_OPEN) and os.access(BIN_XDG_OPEN, os.X_OK)):
        raise BackendError("xdg-open not available", "missing_xdg_open")
    spawn_detached([BIN_XDG_OPEN, "--", target])
    return {"ok": True}


def handle_open_terminal(payload):
    cfg, _ = load_config()
    profile = find_profile(cfg, payload.get("id"))
    abs_path, _ = normalize_mount_path(profile["mountPath"])
    target = resolve_allowed_subpath(abs_path, payload.get("subpath", ""))
    if not os.path.isdir(target):
        raise BackendError("Target folder does not exist", "missing_folder")
    if os.path.isfile(BIN_OMARCHY_TERMINAL) and os.access(BIN_OMARCHY_TERMINAL, os.X_OK):
        spawn_detached([BIN_OMARCHY_TERMINAL, f"--dir={target}"])
    elif os.path.isfile(BIN_XDG_TERMINAL) and os.access(BIN_XDG_TERMINAL, os.X_OK):
        spawn_detached([BIN_XDG_TERMINAL, f"--dir={target}"])
    else:
        raise BackendError("No supported terminal launcher found", "missing_terminal")
    return {"ok": True}


def parse_private_subnets_from_ip_output(raw_text):
    subnets = []
    seen_nets = set()
    local_ips = set()
    for line in str(raw_text or "").splitlines():
        m = re.search(r"\binet\s+(\d+\.\d+\.\d+\.\d+)/(\d+)", line)
        if not m:
            continue
        try:
            ip = ipaddress.IPv4Address(m.group(1))
        except ValueError:
            continue
        if not ip.is_private or ip.is_loopback or ip.is_link_local:
            continue
        local_ips.add(str(ip))
        net = ipaddress.IPv4Network(f"{ip}/24", strict=False)
        net_key = str(net)
        if net_key not in seen_nets:
            seen_nets.add(net_key)
            subnets.append(net)
            if len(subnets) >= MAX_DISCOVER_SUBNETS:
                break
    return subnets, local_ips


def discover_private_subnets():
    if not (os.path.isfile(BIN_IP) and os.access(BIN_IP, os.X_OK)):
        raise BackendError("ip utility not found", "missing_ip")
    rc, out, _ = run_bounded(
        [BIN_IP, "-4", "-o", "addr", "show", "scope", "global"],
        timeout_sec=3.0,
        max_stdout=16384,
    )
    if rc != 0:
        return [], set()
    return parse_private_subnets_from_ip_output(out.decode("utf-8", "replace"))


def handle_discover():
    subnets, local_ips = discover_private_subnets()
    if not subnets:
        return {"ok": True, "devices": []}

    targets = []
    for net in subnets:
        for host_ip in net.hosts():
            ip_str = str(host_ip)
            if ip_str in local_ips:
                continue
            targets.append((ip_str, 1337, "etaHEN"))
            targets.append((ip_str, 2121, "ftpsrv"))

    deadline = time.monotonic() + 5.5
    found = []

    def check_target(item):
        ip_str, port, preset = item
        if time.monotonic() >= deadline:
            return None
        reachable, latency_ms, _ = tcp_probe(ip_str, port, timeout_sec=0.35)
        if reachable:
            return {
                "host": ip_str,
                "port": port,
                "preset": preset,
                "latencyMs": latency_ms,
            }
        return None

    pool = concurrent.futures.ThreadPoolExecutor(max_workers=48)
    futures = [pool.submit(check_target, t) for t in targets]
    try:
        for fut in concurrent.futures.as_completed(futures, timeout=max(0.5, deadline - time.monotonic())):
            try:
                res = fut.result()
            except Exception:
                res = None
            if res:
                found.append(res)
            if len(found) >= MAX_DISCOVER_RESULTS or time.monotonic() >= deadline:
                break
    except concurrent.futures.TimeoutError:
        pass
    finally:
        pool.shutdown(wait=False, cancel_futures=True)

    found.sort(key=lambda d: (d["latencyMs"], d["host"], d["port"]))
    return {"ok": True, "devices": found[:MAX_DISCOVER_RESULTS]}


def handle_copy_path(payload):
    cfg, _ = load_config()
    profile = find_profile(cfg, payload.get("id"))
    abs_path, display_path = normalize_mount_path(profile["mountPath"])
    if not (os.path.isfile(BIN_WL_COPY) and os.access(BIN_WL_COPY, os.X_OK)):
        raise BackendError("wl-copy not available", "missing_wl_copy")
    rc, _, err = run_bounded([BIN_WL_COPY, "--"], stdin_bytes=abs_path.encode("utf-8"), timeout_sec=3.0)
    if rc != 0:
        raise BackendError(clean_text(err.decode("utf-8", "replace"), 120) or "wl-copy failed", "clipboard_error")
    return {"ok": True, "copied": display_path}


def handle_notify(payload):
    title = clean_text(payload.get("title", "PS5 Mount"), 120, strip_markup=True)
    body = clean_text(payload.get("body", ""), 240, strip_markup=True)
    if not body:
        return {"ok": True}
    if os.path.isfile(BIN_OMARCHY_NOTIFY) and os.access(BIN_OMARCHY_NOTIFY, os.X_OK):
        run_bounded([BIN_OMARCHY_NOTIFY, "--", title, body], timeout_sec=5.0)
    elif os.path.isfile(BIN_NOTIFY_SEND) and os.access(BIN_NOTIFY_SEND, os.X_OK):
        run_bounded([BIN_NOTIFY_SEND, "--", title, body], timeout_sec=5.0)
    return {"ok": True}


def main():
    if len(sys.argv) < 2:
        print(json.dumps({"ok": False, "code": "usage", "error": "Missing subcommand"}))
        return 2

    cmd = sys.argv[1]
    try:
        if cmd == "status":
            result = build_status_payload()
        elif cmd == "profile-save":
            result = handle_profile_save(read_stdin_json(required=True))
        elif cmd == "profile-select":
            result = handle_profile_select(read_stdin_json(required=True))
        elif cmd == "profile-delete":
            result = handle_profile_delete(read_stdin_json(required=True))
        elif cmd == "probe":
            result = handle_probe(read_stdin_json(required=True))
        elif cmd == "mount":
            result = handle_mount(read_stdin_json(required=False))
        elif cmd == "unmount":
            result = handle_unmount(read_stdin_json(required=False))
        elif cmd == "open-folder":
            result = handle_open_folder(read_stdin_json(required=False))
        elif cmd == "open-terminal":
            result = handle_open_terminal(read_stdin_json(required=False))
        elif cmd == "copy-path":
            result = handle_copy_path(read_stdin_json(required=False))
        elif cmd == "discover":
            result = handle_discover()
        elif cmd == "notify":
            result = handle_notify(read_stdin_json(required=True))
        else:
            result = {"ok": False, "code": "unknown_command", "error": f"Unknown subcommand: {cmd}"}
    except BackendError as exc:
        result = {"ok": False, "code": exc.code, "error": clean_text(str(exc), 200, strip_markup=True)}
        if exc.extra:
            result.update(exc.extra)
    except Exception as exc:
        result = {"ok": False, "code": "internal_error", "error": clean_text(str(exc), 200, strip_markup=True)}

    sys.stdout.write(json.dumps(result, separators=(",", ":"), ensure_ascii=False))
    sys.stdout.write("\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
