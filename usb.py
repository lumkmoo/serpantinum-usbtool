#!/usr/bin/env python3
"""USB helper: runs unprivileged; only dd is run through pkexec."""
import fcntl, json, os, re, shutil, stat, subprocess, sys, time
from urllib.parse import unquote, urlparse

SYSTEM = ("/", "/boot", "/boot/efi", "/efi", "/nix", "/nix/store", "/home", "/usr", "/var", "[SWAP]")


def pkexec():
    # NixOS keeps the setuid copy in /run/wrappers; the one in the system profile cannot work.
    wrapper = "/run/wrappers/bin/pkexec"
    return wrapper if os.path.exists(wrapper) else shutil.which("pkexec")


def walk(node):
    yield node
    for child in node.get("children") or []:
        yield from walk(child)


def disks():
    out = subprocess.check_output(
        ["lsblk", "-J", "-b", "-o", "PATH,TYPE,TRAN,SIZE,MODEL,LABEL,FSTYPE,MOUNTPOINTS"])
    result = []
    for d in json.loads(out)["blockdevices"]:
        nodes = list(walk(d))
        mounts = [m for n in nodes for m in n.get("mountpoints") or [] if m]
        if d["type"] != "disk" or d.get("tran") != "usb" or not d["size"]:
            continue
        if any(m in SYSTEM for m in mounts):
            continue
        result.append({
            "path": d["path"], "size": d["size"], "model": (d.get("model") or "USB").strip(),
            "mounts": mounts,
            "parts": [{"path": n["path"], "fs": n["fstype"],
                       "mounted": any(n.get("mountpoints") or [])}
                      for n in nodes if n.get("fstype")],
        })
    return result


def find(path, ident=None):
    for d in disks():
        if d["path"] == path:
            if ident and ident != f"{d['size']}:{d['model']}":
                sys.exit("The drive changed. Refresh and select it again.")
            return d
    sys.exit("Not a removable USB disk: " + path)


def run(*argv):
    p = subprocess.run(argv, capture_output=True, text=True)
    if p.returncode:
        sys.exit(p.stderr.strip() or "Command failed")


def unmount(d):
    for p in d["parts"]:
        if p["mounted"]:
            run("udisksctl", "unmount", "-b", p["path"])


def read_pick(result):
    try:
        with open(result) as f:
            return json.load(f)
    except (OSError, ValueError):
        return {}


def pick(result):
    """Open Ski as a file dialog and remember the chosen image."""
    last = read_pick(result).get("iso", "")
    folder = os.path.dirname(last) or os.path.expanduser("~")
    if not shutil.which("ski"):
        save(result, iso=last, error="ski not found", stamp=time.time())
        return
    p = subprocess.run(
        ["ski", "--chooser", "--mode", "open", "--title", "Choose ISO / IMG",
         "--folder", folder,
         "--filter", "ISO / IMG\tg:*.iso\tg:*.img\tg:*.ISO\tg:*.IMG"],
        capture_output=True, text=True)
    lines = p.stdout.splitlines()
    if p.returncode == 0 and lines:
        last = unquote(urlparse(lines[0]).path)
    save(result, iso=last, stamp=time.time())  # also written on cancel


def save(status, **data):
    with open(status + ".tmp", "w") as f:
        json.dump(data, f)
    os.replace(status + ".tmp", status)


def flash(dev, image, status, ident):
    lock = open(status + ".lock", "w")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        sys.exit(0)  # another flash is already running
    try:
        d = find(dev, ident)
        info = os.stat(image)
        if not stat.S_ISREG(info.st_mode) or not os.access(image, os.R_OK):
            sys.exit("Cannot read image file")
        if info.st_size > d["size"]:
            sys.exit("Image is larger than the drive")
        save(status, state="running", percent=0, message="Waiting for password...")
        unmount(d)
        find(dev, ident)  # check again right before writing
        p = subprocess.Popen(
            [pkexec(), shutil.which("dd"), "if=" + os.path.abspath(image),
             "of=" + dev, "bs=4M", "oflag=direct", "conv=fsync", "status=progress"],
            stderr=subprocess.PIPE)
        buf, tail = b"", ""
        while chunk := p.stderr.read1(4096):
            *lines, buf = re.split(rb"[\r\n]", buf + chunk)
            for line in lines:
                text = line.decode(errors="replace")
                if not text:
                    continue
                tail = text
                m = re.match(r"(\d+) bytes", text)
                if m:
                    pct = min(99, int(m[1]) * 100 // max(info.st_size, 1))
                    save(status, state="running", percent=pct, message="Writing...")
        if p.wait():
            reason = "Password dialog closed" if p.returncode == 126 else tail or "dd failed"
            sys.exit(f"{reason} (code {p.returncode})")
        save(status, state="done", percent=100, message="Done. Safe to eject.")
    except (Exception, SystemExit) as e:
        save(status, state="error", percent=0, message=str(e))


def read_status(status):
    try:
        with open(status) as f:
            data = json.load(f)
    except (OSError, ValueError):
        return {"state": "idle"}
    if data["state"] == "running":
        with open(status + ".lock", "a") as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                data = {"state": "error", "message": "Flash was interrupted"}
            except OSError:
                pass
    return data


def main():
    cmd, args = sys.argv[1], sys.argv[2:]
    if cmd == "list":
        print(json.dumps({"disks": disks()}))
    elif cmd == "pick":
        pick(args[0])
    elif cmd == "mount":
        for p in find(args[0])["parts"]:
            if not p["mounted"] and p["fs"] not in ("swap", "crypto_LUKS"):
                run("udisksctl", "mount", "-b", p["path"])
    elif cmd == "eject":
        unmount(find(args[0]))
        run("udisksctl", "power-off", "-b", args[0])
    elif cmd == "format":
        dev, fs, label, ident = args
        if fs not in ("vfat", "exfat", "ext4") or not re.fullmatch(r"[A-Za-z0-9_-]{0,11}", label):
            sys.exit("Label: up to 11 of A-Z 0-9 _ -")
        unmount(find(dev, ident))
        options = "{'label': <'%s'>}" % label if label else "{}"
        run("gdbus", "call", "--system", "--timeout", "600",
            "--dest", "org.freedesktop.UDisks2",
            "--object-path", "/org/freedesktop/UDisks2/block_devices/" + os.path.basename(dev),
            "--method", "org.freedesktop.UDisks2.Block.Format", fs, options)
    elif cmd == "flash":
        flash(*args)
    elif cmd == "status":
        print(json.dumps({"job": read_status(args[0]), "pick": read_pick(args[1])}))


if __name__ == "__main__":
    try:
        main()
    except FileNotFoundError as e:
        sys.exit(f"Missing program: {e.filename}")
