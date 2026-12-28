# USB Tool

A Serpantinum quick actions tab to mount, eject, format and flash USB drives.

**Format and Flash erase the whole drive.**

## Requirements

`python3`, `lsblk`, `udisksctl` (udisks2), `gdbus` (glib), `dd`, `pkexec` (polkit) and [Ski](https://github.com/ilyamiro/Ski).

NixOS:

```nix
services.udisks2.enable = true;
security.polkit.enable = true;
security.polkit.enablePkexecWrapper = true; # only on releases that have this option
environment.systemPackages = with pkgs; [ python3 glib ];
```

## Permission

`exec`: runs `usb.py`, which calls the programs above. Only `dd` runs as root, through `pkexec`.

## Notes

- Only USB disks are listed; disks holding system mount points are hidden.
- `dd` suits Linux images. Windows ISOs will not boot when written this way.
- Format writes a file system to the whole drive, without a partition table.
