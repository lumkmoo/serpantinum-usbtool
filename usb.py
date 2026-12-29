#!/usr/bin/env python3
"""USB helper: runs unprivileged; only dd is run through pkexec."""
import fcntl, json, os, re, shutil, stat, subprocess, sys, time
from urllib.parse import unquote, urlparse

SYSTEM = ("/", "/boot", "/boot/efi", "/efi", "/nix", "/nix/store", "/home", "/usr", "/var", "[SWAP]")


def pkexec():
    # NixOS keeps the setuid copy in /run/wrappers; the one in the system profile cannot work.
    wrapper = "/run/wrappers/bin/pkexec"
    return wrapper if os.path.exists(wrapper) else shutil.which("pkexec")


def message(key, text, arg=""):
    """A message the tab can translate: its key, the English text and one value."""
    return json.dumps({"key": key, "text": text, "arg": arg})


def fail(key, text, arg=""):
    sys.exit(message(key, text, arg))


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
                fail("changed", "The drive changed. Refresh and select it again.")
            return d
    fail("not_usb", "Not a removable USB disk: {x}", path)


def run(*argv):
    p = subprocess.run(argv, capture_output=True, text=True)
    if p.returncode:
        error = p.stderr.strip()
        if re.search("busy", error, re.I):
            fail("in_use", "The drive is in use.")
        if "NotAuthorized" in error or "Not authorized" in error:
            fail("not_allowed", "Permission was refused.")
        last = error.splitlines()[-1] if error else argv[0]
        fail("failed", "Failed: {x}", re.sub(r"^.*GDBus\.Error:[\w.]+:\s*", "", last))


def mount(dev):
    usable = [p for p in find(dev)["parts"] if p["fs"] not in ("swap", "crypto_LUKS")]
    if not usable:
        fail("no_fs", "The drive has no file system to mount. Format it first.")
    for p in usable:
        if not p["mounted"]:
            run("udisksctl", "mount", "-b", p["path"])
    print(message("mounted", "Mounted at {x}", ", ".join(find(dev)["mounts"])))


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
        save(result, iso=last, error=message("no_program", "Missing program: {x}", "ski"), stamp=time.time())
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


def flash(dev, image, status, ident, job):
    lock = open(status + ".lock", "w")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        sys.exit(0)  # another flash is already running

    def report(state, percent, text):
        save(status, job=int(job), state=state, percent=percent, message=text)

    try:
        # written first, so the tab never mistakes an older result for this job
        report("running", 0, message("starting", "Starting..."))
        d = find(dev, ident)
        info = os.stat(image)
        if not stat.S_ISREG(info.st_mode) or not os.access(image, os.R_OK):
            fail("bad_image", "Cannot read the image file.")
        if info.st_size > d["size"]:
            fail("too_big", "The image is larger than the drive.")
        elevate, dd = pkexec(), shutil.which("dd")
        for name, path in (("pkexec", elevate), ("dd", dd)):
            if not path:
                fail("no_program", "Missing program: {x}", name)
        report("running", 0, message("password", "Waiting for password..."))
        unmount(d)
        find(dev, ident)  # check again right before writing
        p = subprocess.Popen(
            [elevate, dd, "if=" + os.path.abspath(image),
             "of=" + dev, "bs=4M", "oflag=direct", "conv=fsync,nocreat", "status=progress"],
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
                    report("running", pct, message("writing", "Writing..."))
        if p.wait():
            if p.returncode == 126:
                fail("cancelled", "The password dialog was closed.")
            fail("failed", "Failed: {x}", f"{tail or 'dd'} (code {p.returncode})")
        report("done", 100, message("flashed", "Done. Safe to eject."))
    except (Exception, SystemExit) as e:
        report("error", 0, str(e))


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
                data.update(state="error", message=message("interrupted", "Flash was interrupted."))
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
        mount(args[0])
    elif cmd == "eject":
        unmount(find(args[0]))
        run("udisksctl", "power-off", "-b", args[0])
    elif cmd == "format":
        dev, fs, label, ident = args
        if fs not in ("vfat", "exfat", "ext4") or not re.fullmatch(r"[A-Za-z0-9_-]{0,11}", label):
            fail("bad_label", "Label: up to 11 of A-Z 0-9 _ -")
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
        fail("no_program", "Missing program: {x}", e.filename)
