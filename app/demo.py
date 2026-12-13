"""Fake host for UI development without a Proxmox server (LUM_DEMO=true).

Containers and VMs are simulated; the app version lookup (ct script + GitHub release)
still goes to the real community-scripts repo and GitHub.
"""

import asyncio
import random
import time
from collections.abc import AsyncIterator

from .apps import AppCatalog
from .host import _ANSI, ContainerInfo, HostCommandError

# vmid, name, status, tags, pkg manager, ct script, installed app version, type
_CONTAINERS = [
    (101, "homeassistant", "running", "community-script;smarthome", "apt", "homeassistant", "", "lxc"),
    (102, "adguard", "running", "community-script;network", "apt", "adguard", "0.107.40", "lxc"),
    (103, "tandoor", "running", "community-script;recipes", "apt", "tandoor", "2.0.0", "lxc"),
    (104, "vaultwarden", "running", "community-script", "apk", "vaultwarden", "1.30.0", "lxc"),
    (105, "test-debian", "stopped", "", "apt", None, "", "lxc"),
    (106, "forgejo", "running", "community-script;git", "apt", "forgejo", "14.0.2", "lxc"),     # Codeberg
    (107, "motioneye", "running", "community-script;camera", "apt", "motioneye", "0.42.1", "lxc"),  # PyPI
    (108, "backup-server", "running", "no-lum", "apt", None, "", "lxc"),  # hidden from LUM
    (109, "my-webapp", "running", "no-app", "apt", "tandoor", "2.0.0", "lxc"),  # no app updates
    (110, "unifi-os", "running", "community-script;network", "apt", "unifi-os-server", "", "lxc"),  # built-in updater
    (200, "debian-vm", "running", "", "apt", None, "", "qemu"),
    (201, "windows-vm", "running", "", "unknown", None, "", "qemu"),  # no guest agent
]
NO_AGENT = {201}
PVE2 = {106, 200, 201}  # a two-node cluster: these live on the second node

# realistic pending updates: (package, installed, new)
_PACKAGES = [
    ("libc6", "2.41-12+deb13u3", "2.41-12+deb13u4"),
    ("libc-bin", "2.41-12+deb13u3", "2.41-12+deb13u4"),
    ("openssl", "3.5.6-1~deb13u2", "3.5.7-1~deb13u3"),
    ("libssl3t64", "3.5.6-1~deb13u2", "3.5.7-1~deb13u3"),
    ("bash", "5.2.37-2+b9", "5.2.37-2+b10"),
    ("tzdata", "2026b-0+deb13u1", "2026c-0+deb13u1"),
    ("curl", "8.14.1-2+deb13u1", "8.14.1-2+deb13u2"),
    ("libcurl4t64", "8.14.1-2+deb13u1", "8.14.1-2+deb13u2"),
    ("systemd", "257.12-1~deb13u1", "257.13-1~deb13u1"),
    ("libsystemd0", "257.12-1~deb13u1", "257.13-1~deb13u1"),
    ("udev", "257.12-1~deb13u1", "257.13-1~deb13u1"),
    ("perl-base", "5.40.1-6", "5.40.1-6+deb13u1"),
    ("libsqlite3-0", "3.46.1-7+deb13u1", "3.46.1-7+deb13u2"),
    ("xz-utils", "5.8.1-1+deb13u1", "5.8.1-1+deb13u2"),
    ("liblzma5", "5.8.1-1+deb13u1", "5.8.1-1+deb13u2"),
    ("openssh-client", "1:10.0p1-7", "1:10.0p1-7+deb13u1"),
    ("libexpat1", "2.7.1-2", "2.8.3-1~deb13u1"),
    ("login", "1:4.16.0-2+really2.41-5", "1:4.16.0-2+really2.41.5-0+deb13u1"),
    ("util-linux", "2.41-5", "2.41.5-0+deb13u1"),
    ("mount", "2.41-5", "2.41.5-0+deb13u1"),
    ("libblkid1", "2.41-5", "2.41.5-0+deb13u1"),
    ("e2fsprogs", "1.47.2-3+b11", "1.47.2-3+b12"),
    ("gzip", "1.13-1", "1.13-1+deb13u1"),
    ("ca-certificates", "20250419", "20250419+deb13u1"),
]
# packages fixed by a Debian security advisory come from <suite>-security,
# the others from a point release
_SECURITY = {"libc6", "libc-bin", "openssl", "libssl3t64", "curl", "libcurl4t64", "openssh-client",
             "libexpat1", "xz-utils", "liblzma5"}
AGENT_ERROR = (
    "error: QEMU guest agent not reachable in VM {} - install qemu-guest-agent in the VM "
    "and enable 'QEMU Guest Agent' in its Proxmox options"
)


def _ct(vmid: int):
    return next(c for c in _CONTAINERS if c[0] == vmid)


class DemoHostClient:
    def __init__(self, catalog: AppCatalog):
        self._catalog = catalog
        self._updated: set[int] = set()
        self._pending = {c[0]: random.sample(_PACKAGES, random.randint(0, 12)) for c in _CONTAINERS}
        self._versions = {c[0]: c[6] for c in _CONTAINERS}
        self._snapshots: dict[int, list[dict]] = {c[0]: [] for c in _CONTAINERS}  # newest first
        self._booted = {c[0]: time.time() - random.randint(3600, 30 * 86400) for c in _CONTAINERS}
        # restart needed: vmid -> (reboot flag, services using replaced libraries)
        self._restart: dict[int, tuple[bool, list[str]]] = {107: (False, ["motioneye.service"]), 200: (True, [])}
        # a few vzdump backups made by LUM, newest first
        now = int(time.time())
        self._backups: dict[int, list[dict]] = {c[0]: [] for c in _CONTAINERS}
        for vmid, days, storage, size, protected in [(103, 2, "pbs", 1_843_000_000, 0),
                                                     (103, 9, "pbs", 1_790_000_000, 1),
                                                     (200, 4, "local", 6_200_000_000, 0)]:
            ctime = now - days * 86400
            kind = "qemu" if vmid >= 200 else "lxc"
            self._backups[vmid].append({"id": ctime, "ctime": ctime, "storage": storage, "size": size,
                                        "protected": protected,
                                        "volid": f"{storage}:backup/vzdump-{kind}-{vmid}-{ctime}.tar.zst"})

    async def wrapper_version(self) -> int:
        from . import REQUIRED_WRAPPER_VERSION

        return REQUIRED_WRAPPER_VERSION

    async def nodes(self) -> list[dict]:
        from . import REQUIRED_WRAPPER_VERSION

        return [{"node": "pve1", "online": 1, "local": 1, "wrapper": REQUIRED_WRAPPER_VERSION},
                {"node": "pve2", "online": 1, "local": 0, "wrapper": REQUIRED_WRAPPER_VERSION}]

    async def host_check(self, node: str = "") -> dict:
        node = node or "pve1"
        await asyncio.sleep(0.3)
        lists = int(time.time() - 5 * 3600)
        if node == "pve2":  # up to date, but still on the old kernel
            return {"node": node, "pve": "9.0.10", "kernel": "6.14.8-2-pve", "newest_kernel": "6.14.11-3-pve",
                    "reboot_flag": 0, "lists": lists, "packages": []}
        return {"node": node, "pve": "9.0.10", "kernel": "6.14.11-3-pve", "newest_kernel": "6.14.11-3-pve",
                "reboot_flag": 0, "lists": lists, "packages": [
                    "pve-manager/stable 9.0.11 all [upgradable from: 9.0.10]",
                    "proxmox-kernel-6.14/stable 6.14.11-4 all [upgradable from: 6.14.11-3]",
                    "libssl3t64/trixie-security 3.5.1-1+deb13u2 amd64 [upgradable from: 3.5.1-1+deb13u1]",
                    "openssl/trixie-security 3.5.1-1+deb13u2 amd64 [upgradable from: 3.5.1-1+deb13u1]",
                    "zfsutils-linux/stable 2.3.4-pve1 amd64 [upgradable from: 2.3.3-pve1]",
                ]}

    async def list_containers(self) -> list[dict]:
        await asyncio.sleep(0.2)
        return [{"vmid": c[0], "name": c[1], "status": c[2], "tags": c[3], "type": c[7],
                 "node": "pve2" if c[0] in PVE2 else "pve1",
                 "uptime": int(time.time() - self._booted[c[0]]) if c[2] == "running" else 0}
                for c in _CONTAINERS]

    async def info(self, vmid: int) -> ContainerInfo:
        if vmid in NO_AGENT:
            raise HostCommandError("info", 5, AGENT_ERROR.format(vmid))
        c = _ct(vmid)
        return ContainerInfo(pkg_manager=c[4], community_script=c[5] is not None, script=c[5])

    async def check(self, vmid: int) -> list[str]:
        await asyncio.sleep(random.uniform(0.3, 1.0))
        if _ct(vmid)[4] == "apk":
            return [f"{name}-{old} < {new}" for name, old, new in self._pending[vmid]]
        return [f"{name}/{'stable-security' if name in _SECURITY else 'stable'} {new} amd64 [upgradable from: {old}]"
                for name, old, new in self._pending[vmid]]

    async def space(self, vmid: int, storage: str = "") -> dict:
        size = 20_000_000 if _ct(vmid)[7] == "qemu" else 4_000_000  # KiB
        free = 180_000 if vmid == 104 else size // 3  # vaultwarden: almost full
        sp = {"guest_size_kb": size, "guest_avail_kb": free}
        if storage:
            last = self._backups[vmid][0]["size"] if self._backups[vmid] else 0
            sp.update(storage_type="pbs" if storage == "pbs" else "dir", storage_avail_kb=40_000_000,
                      last_backup_bytes=last, guest_used_bytes=(size - free) * 1024)
        return sp

    async def restart_needed(self, vmid: int) -> tuple[bool, list[str]]:
        return self._restart.get(vmid, (False, []))

    def restart(self, vmid: int, background: bool = False) -> AsyncIterator[str]:
        self._restart.pop(vmid, None)
        self._booted[vmid] = time.time()
        label = "VM" if _ct(vmid)[7] == "qemu" else "container"
        return self._fake_stream([f"restarting {label} {vmid}", "shutting down …", "starting …", "restart done"])

    async def app_info(self, vmid: int, app: str) -> dict[str, str]:
        # no Pi-hole or WGDashboard among the demo guests; the shape of the real output
        if app == "wgdashboard":
            return {}
        return {"CORE_VERSION": "v6.1", "WEB_VERSION": "v6.2", "FTL_VERSION": "v6.2.3"}

    async def app_version(self, vmid: int, app: str) -> str:
        if vmid in self._updated:  # after a demo app update report the real latest version
            src = await self._catalog.source(_ct(vmid)[5])
            return (await self._catalog.latest(src) if src else None) or ""
        return self._versions[vmid]

    async def pkg_version(self, vmid: int, manager: str, package: str) -> str:
        return self._versions[vmid]

    async def _fake_stream(self, lines: list[str], exit_status: int = 0) -> AsyncIterator[str]:
        for line in lines:
            await asyncio.sleep(0.15)
            yield _ANSI.sub("", line)  # like HostClient._stream
        if exit_status:
            raise HostCommandError("demo", exit_status, "simulated")

    def upgrade(self, vmid: int, cleanup: bool = True) -> AsyncIterator[str]:
        lines = self._upgrade_lines(vmid)
        if cleanup:
            if _ct(vmid)[4] == "apk":
                lines += ["--- cleanup: apk cache clean", "--- cleanup freed 14 MB"]
            else:
                lines += ["--- cleanup: apt-get autoremove, apt-get clean", "Reading package lists...",
                          "The following packages will be REMOVED:", "  linux-image-6.12.38+deb13-amd64"
                          if _ct(vmid)[7] == "qemu" else "  libicu72",
                          "0 upgraded, 0 newly installed, 1 to remove and 0 not upgraded.",
                          f"--- cleanup freed {312 if _ct(vmid)[7] == 'qemu' else 87} MB"]
        return self._fake_stream(lines)

    def _upgrade_lines(self, vmid: int) -> list[str]:
        pkgs, self._pending[vmid] = self._pending[vmid], []
        # replaced libraries: the services using them keep the old code until restarted
        if {"libc6", "openssl", "libssl3t64", "systemd"} & {n for n, _, _ in pkgs}:
            reboot, services = self._restart.get(vmid, (False, []))
            self._restart[vmid] = (reboot, sorted({*services, "cron.service", "ssh.service"}))
        if _ct(vmid)[4] == "apk":
            lines = ["fetch https://dl-cdn.alpinelinux.org/alpine/v3.22/main/x86_64/APKINDEX.tar.gz"]
            lines += [f"({i}/{len(pkgs)}) Upgrading {n} ({o} -> {v})" for i, (n, o, v) in enumerate(pkgs, 1)]
            lines.append(f"OK: 48 MiB in {60 + len(pkgs)} packages")
            return lines
        names = " ".join(n for n, _, _ in pkgs)
        lines = [
            "Hit:1 http://deb.debian.org/debian trixie InRelease",
            "Get:2 http://security.debian.org/debian-security trixie-security InRelease [43.4 kB]",
            "Reading package lists...", "Building dependency tree...", "Reading state information...",
            "Calculating upgrade...",
        ]
        if pkgs:
            lines += ["The following packages will be upgraded:", f"  {names}"]
        lines.append(f"{len(pkgs)} upgraded, 0 newly installed, 0 to remove and 0 not upgraded.")
        for n, o, v in pkgs:
            lines += [f"Unpacking {n} ({v}) over ({o}) ...", f"Setting up {n} ({v}) ..."]
        if pkgs:
            lines.append("Processing triggers for libc-bin (2.41-12+deb13u4) ...")
        if _ct(vmid)[7] == "qemu":
            lines.insert(0, f"running in VM {vmid} through the QEMU guest agent - "
                            "the output appears when the update has finished")
        return lines

    def app_update(self, vmid: int) -> AsyncIterator[str]:
        if vmid == 110:  # the script only prints a hint (with the usual terminal codes) and exits 0
            return self._fake_stream(["\x1b[H\x1b[J\x1b[3J   __  __      _ _______", "",
                                      "\x1b[K  🚀  \x1b[1;92mThe app offers a built-in updater. Please use it.\x1b[m"])
        if vmid == 104:  # show how a deliberately skipped update looks
            return self._fake_stream(["⚠️ Container has 1 CPU / 512 MB, script requires 2 CPU / 1024 MB"], 113)
        return self._app_update_lines(vmid)

    async def _app_update_lines(self, vmid: int) -> AsyncIterator[str]:
        script = _ct(vmid)[5]
        app = script.capitalize()
        src = await self._catalog.source(script)
        latest = (await self._catalog.latest(src) if src else None) or "latest"
        self._updated.add(vmid)
        async for line in self._fake_stream([
            f"✔️ Update available: {app} {self._versions[vmid] or '?'} -> {latest}",
            "⏳ Stopping Service", "✔️ Stopped Service",
            "⏳ Backing up configuration", "✔️ Backed up configuration",
            f"⏳ Updating {app}", f"✔️ Updated {app}",
            "⏳ Starting Service", "✔️ Started Service",
            "✔️ Updated successfully!",
        ]):
            yield line

    def snapshot(self, vmid: int, name: str) -> AsyncIterator[str]:
        if any(x["name"] == name for x in self._snapshots[vmid]):
            return self._fake_stream([f"snapshot name '{name}' already used"], 255)
        self._snapshots[vmid].insert(0, {"name": name, "snaptime": int(time.time())})
        label = "VM" if _ct(vmid)[7] == "qemu" else "CT"
        return self._fake_stream([f"snapshot {name} created for {label} {vmid}"])

    async def snapshots(self, vmid: int) -> list[dict]:
        return list(self._snapshots[vmid])

    def prune_snapshots(self, vmid: int, keep: int) -> AsyncIterator[str]:
        drop = self._snapshots[vmid][keep:]
        del self._snapshots[vmid][keep:]
        return self._fake_stream([f"deleted snapshot {x['name']}" for x in drop])

    async def delete_snapshot(self, vmid: int, name: str) -> None:
        await asyncio.sleep(4)  # like a real one: takes a few seconds
        if not any(x["name"] == name for x in self._snapshots[vmid]):
            raise HostCommandError("delete-snapshot", 2, f"snapshot {name} does not exist (anymore)")
        self._snapshots[vmid] = [x for x in self._snapshots[vmid] if x["name"] != name]

    async def backups(self, vmid: int) -> list[dict]:
        return list(self._backups[vmid])

    async def delete_backup(self, vmid: int, backup_id: int) -> None:
        await asyncio.sleep(7)  # pvesm free on a PBS takes a while
        match = [b for b in self._backups[vmid] if b["id"] == backup_id]
        if len(match) != 1:
            raise HostCommandError("delete-backup", 2, f"no single LUM backup with id {backup_id}")
        if match[0]["protected"]:
            raise HostCommandError("delete-backup", 2, f"backup {match[0]['volid']} is protected")
        self._backups[vmid].remove(match[0])

    def restore_backup(self, vmid: int, backup_id: int) -> AsyncIterator[str]:
        match = [b for b in self._backups[vmid] if b["id"] == backup_id]
        if len(match) != 1:
            return self._fake_stream([f"error: no single LUM backup with id {backup_id}"], 2)
        self._snapshots[vmid] = []  # Proxmox drops the snapshots on a restore
        label = "VM" if _ct(vmid)[7] == "qemu" else "container"
        return self._fake_stream([
            f"shutting down {label} {vmid}", f"restoring {label} {vmid} from {match[0]['volid']}",
            "extracting archive …", "Total bytes read: 1843000000 (1.8GiB)",
            f"starting {label} {vmid}", "restore done",
        ])

    def rollback(self, vmid: int, name: str) -> AsyncIterator[str]:
        if not any(x["name"] == name for x in self._snapshots[vmid]):
            return self._fake_stream([f"error: snapshot {name} does not exist (anymore)"], 2)
        self._updated.discard(vmid)
        self._versions[vmid] = _ct(vmid)[6]
        return self._fake_stream([
            f"shutting down container {vmid}", f"rolling back to {name}",
            f"starting container {vmid}", "rollback done",
        ])

    def backup(self, vmid: int, storage: str, mode: str) -> AsyncIterator[str]:
        ctime = int(time.time())
        self._backups[vmid].insert(0, {"id": ctime, "ctime": ctime, "storage": storage, "size": 1_500_000_000,
                                       "protected": 0, "volid": f"{storage}:backup/vzdump-{vmid}-{ctime}.tar.zst"})
        return self._fake_stream([
            f"INFO: starting new backup job: vzdump {vmid} --storage {storage} --mode {mode}",
            f"INFO: creating vzdump archive 'vzdump-lxc-{vmid}-{time.strftime('%Y_%m_%d-%H_%M_%S')}.tar.zst'",
            "INFO: Finished Backup of VM",
        ])

    def prune_backups(self, vmid: int, storage: str, keep: int) -> AsyncIterator[str]:
        return self._fake_stream([])
