# Virtual machines: a place to break things

You cannot learn to repair a system on the one you depend on. KVM and libvirt give me machines that exist for an afternoon:
create, break, understand, delete. **There is no permanent machine, on purpose.** What stays is the note about what I learned.

| Tool | What it does here |
|---|---|
| KVM | The engine inside the Linux kernel |
| libvirt, `virsh` | Create, start, stop, snapshot, delete |
| `virt-install` | A machine from one command |
| `virt-customize` | Change the disk of a machine that is switched off, for example a lost password |
| Cockpit | The same with a mouse, and the machine's screen in the browser |

```sh
virt-install --name lab --memory 8192 --vcpus 4 \
  --disk size=60 --cdrom ubuntu-server.iso \
  --os-variant ubuntu26.04 --network network=default
```

Two networks: one reaches the internet, the other is **isolated**, so its machines only see each other. A suspicious file is opened there.

## What they were used for

- **The disaster drill.** An empty Ubuntu machine with one job: become the server again, from the backups and the written runbook only.
  3 h 15 min, 12 gaps found. See [lessons learned](lessons-learned.md#7-disaster-drill-3-h-15-min-and-12-gaps).
- **A Windows 11 machine,** to learn remote access and drivers. It took 44 GB and was no longer used: deleted, its definition is kept in Git.

## Three breakdowns worth remembering

**Windows does not start** (`INACCESSIBLE_BOOT_DEVICE`). I had switched the disk to a faster virtual controller, and Windows had no
driver for it: it could not see its own disk. Back to the old controller, start, install the driver, then switch again.
*Write each change down before making it. It is the only reverse gear.*

**Remote desktop does not answer.** `ss -tulpn` showed two programs that wanted port 3389: the Linux host's own xrdp and the forwarding
to the virtual machine. `fuser` named the right one, it was stopped, and nothing had to be reinstalled.
*Before reinstalling, ask the system who is sitting in that place.*

**The password in my notes was wrong,** on the day of the drill. With the machine off, `virt-customize` wrote a new one straight to the disk.
*Whoever has the disk has the machine. That is true for me, and for a thief.*
