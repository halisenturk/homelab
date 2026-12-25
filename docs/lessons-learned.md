# Lessons learned

Short write-ups of real problems on this server: what happened, why, the fix, and what I took away.

## 1. "Active" firewall that wasn't filtering
**What:** `systemctl is-active ufw` said `active`, so the firewall was assumed to be on. `sudo ufw status` said `inactive`:
the unit only loads rules at boot, it doesn't tell you whether filtering is enabled.
**Fix:** rules rebuilt from scratch (default deny inbound, narrow allows per interface/subnet/port), a copy of the rules kept in Git.
**Takeaway:** check the thing itself, not a proxy for it.

## 2. The monitor died with the server (22 hours of silence)
**What:** the server was off for almost a day and no alert came. Uptime Kuma runs *on* the server, so it went down too.
**Fix:** a systemd timer pings healthchecks.io every 5 minutes. When the pings stop, healthchecks.io (outside the house) sends a Telegram alert after ~15 minutes.
**Takeaway:** at least one watcher must live outside what it watches.

## 3. A nightly job failed silently for two weeks
**What:** a nightly automation (Claude Code session handover) failed every night for two weeks. Kuma only checks "is it up?", and a oneshot job isn't "up" or "down".
The cause was a missing `--` in a CLI call: an option that accepts several values swallowed the prompt as a directory name.
**Fix:** the `--` (end of options), and `OnFailure=notify-failure@%n.service` on every scheduled job → any failure sends a Telegram message with the unit name and the log command.
**Takeaway:** alert on *results* of scheduled work, not only on availability.

## 4. An OS upgrade quietly disabled package sources
**What:** after a release upgrade, third-party apt sources (Docker, Tailscale, Node.js) were disabled. `apt upgrade` ran fine and reported nothing to do, but Docker, Tailscale and Node.js were frozen at their old versions.
**Fix:** sources re-enabled for the new release; the monthly update script now also lists disabled sources and compares every running image with upstream.
**Takeaway:** "the update ran" and "the update arrived" are different checks.

## 5. A CPU limit that crashed its own daemon 17,000+ times
**What:** to cut temperature spikes, a max frequency of 3.4 GHz was set in the CPU power daemon's config. When turbo got switched off,
the hardware maximum dropped to 2.6 GHz, the configured value fell outside the allowed range, and the daemon exited with an error.
systemd restarted it each time, and it failed again: **17,555 restarts** in ~22 hours. The original test had checked the service 8 seconds after the change,
before the failing condition ever happened.
**Diagnosis:** restart counter (`NRestarts`), timing matched with Prometheus data (hours spent at 2.6 GHz), and a reproduction of the
validation logic with the old and new settings.
**Fix:** the limit moved to the kernel (`intel_pstate/max_perf_pct=79`, made persistent with a `tmpfiles.d` entry), which the daemon never touches.
Turbo has switched off and on many times since (visible in Prometheus): 0 restarts.
**Takeaway:** test a fix under the condition that breaks it, and watch restart counters, not just `is-active`.

## 6. The reverse proxy and Funnel both wanted port 443
**What:** a public app already used port 443 on the server's tailnet IP through Tailscale Funnel; Caddy needed 443 too.
**Fix:** Caddy runs inside the network namespace of its **own Tailscale container** (`network_mode: service:tailscale`), so it has its own tailnet IP and its own 443.
**Takeaway:** the sidecar pattern gives a service its own network identity without touching the host.

## 7. Disaster drill: 3 h 15 min and 12 gaps
**What:** the whole server was rebuilt from backups into an empty VM, following only the written runbook.
**Found:** 12 gaps between the runbook and reality.
**Fix:** all 12 fixed in the backup scripts and the runbook. Later, a full restore from the off-site copy was compared file by file with the source: identical.
**Takeaway:** a backup is not a backup until it has been restored.

## 8. The backup did not contain everything
**What:** an audit compared the list of folders on the server with the list of folders in the backup. Notes, system settings and a large work archive
were missing: they had been created after the script was written.
**Fix:** wider scope, a second disk, every night instead of every week. The audit now repeats that comparison.
**Takeaway:** the scope of a backup ages. Read it again with every new project.

## 9. The disk that could have filled another one
**What:** noticed while setting up the second backup disk: when it is not mounted, its folder still exists, empty, on the *system* disk.
A backup would have written there without complaint until the system was full.
**Fix:** the empty folder is locked (`chattr +i`). Without the disk, writing fails and the alert goes out.
**Takeaway:** a loud failure is better than a success in the wrong place.

## 10. One share for the whole house
**What:** the audit asked what would happen if a Windows computer at home caught ransomware. The file share gave it write access to everything,
backups included.
**Fix:** read-only by default, sensitive files hidden, and one separate share for the single folder that needs writing.
**Takeaway:** a convenient share is also a convenient road.

## 11. One small error could have cancelled the whole night
**What:** the backup script started with `set -e`: stop at the first error. A review asked what happens on a night when one container is stopped.
Answer: that step fails, the script stops, and *no* copy leaves the house, although everything else was healthy.
**Fix:** each step runs even if another one failed. The error is remembered, and the job still ends with a failure, so the alert goes out.
**Takeaway:** `set -e` is right when each step needs the one before. Independent steps have to fail independently.

## 12. An update without a way back
**What:** the monthly routine knew how to go forward only. This server uses ext4, which has no snapshots, and a package mirror keeps only the newest
version: after a bad update there was nothing to return to.
**Fix:** [`server-care`](../scripts/maintenance/server-care.sh) saves the old packages before it installs the new ones, and compares every service before and after.
Building it in a virtual machine showed things no review had: while systemd updates itself it does not answer for a moment, and a script that
reads silence as "finished" stops watching too early.
**Takeaway:** write the way back before the way forward, and test both where breaking is free.

## 13. Small ones
- **Containers can't reach the host's own `*.ts.net` name** (since Tailscale 1.106): Uptime Kuma now uses public DNS and checks public apps the way a visitor reaches them.
- **A daemon using CPU while idle:** the accounts service kept looking for a deleted user's cache file. The file was moved aside, CPU went to 0.
- **A form that refused its own site:** behind the reverse proxy, Paperless showed its login page but rejected the password. Its protection against
  forged forms did not know the new name. Putting a proxy in front of an app changes its address, and the app has to be told.
- **An automation that failed politely:** a workflow kept querying a search engine I had removed weeks earlier. Before deleting a service, look at who calls it.
- **33,000 errors in four days:** a service kept looking for a serial port that does not exist, and the system log reached 4 GB. Service off, log size capped.
- **Unbounded container logs:** added a size limit for every container (`/etc/docker/daemon.json`: 20 MB × 3).
- **A stuck `grep` kept the CPU hot:** led to the "CPU high for 45 min" alert, with a threshold back-tested on 10 days of data.
