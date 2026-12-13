#!/usr/bin/env bash
# lxc-update-wrapper - runs on the Proxmox host.
#
# Used as SSH "forced command" so the update manager can only execute the
# verbs below, never an arbitrary shell. Install:
#   install -m 0755 lxc-update-wrapper.sh /usr/local/bin/lxc-update-wrapper
# and in /root/.ssh/authorized_keys:
#   command="/usr/local/bin/lxc-update-wrapper",no-port-forwarding,no-X11-forwarding,no-agent-forwarding,no-pty ssh-ed25519 AAAA... lxc-update-manager
#
# Works for LXC containers (pct) and QEMU VMs (qm). Inside a VM commands run
# through the QEMU guest agent, which must be installed and enabled.
#
# In a cluster LUM talks to one node. "list" covers the guests of all online nodes;
# a verb for a guest on another node is passed on to the wrapper there over the
# cluster's own root SSH (install the wrapper on every node - the installer does).
#
# Verbs:
#   version                   version of this script (WRAPPER_VERSION)
#   list                      JSON list of all containers and VMs (with "type" and "node")
#   nodes                     JSON list of the cluster nodes with their wrapper version
#   host-check [node]         the Proxmox host itself, read only: JSON with upgradable
#                             packages (apt lists as refreshed daily by Proxmox), PVE
#                             version, running / newest kernel, reboot flag
#   info     <vmid>           pkg=<apt|apk|unknown> / community=<0|1> / script=<ct script name>
#   check    <vmid>           one upgradable package per line
#   upgrade  <vmid> [clean|keep]  OS upgrade (streams output; for VMs at the end), then
#                             clean = apt autoremove + apt clean / apk cache clean,
#                             keep = no cleanup; without (LUM < 0.15) = apt autoremove
#   app-version <vmid> <app>  installed app version (~/.<app>, written by the check_for_* / fetch_and_deploy_* helpers)
#   pkg-version <vmid> <pip|npm> <package>  installed version of a pip / npm package
#   app-info <vmid> <app>     version of an app with its own updater (fixed list:
#                             pihole = /etc/pihole/versions, wgdashboard = DashboardConfig.py)
#   app-update <vmid>         community-scripts "update" in silent mode (PHS_SILENT=1), LXC only
#                             exit 75 = needs interactive mode, 113 = under-provisioned,
#                             114 = /boot storage low
#   restart-needed <vmid>     reboot=<0|1> (reboot-required flag, VM: newer kernel installed)
#                             services=<units/processes still using replaced libraries>
#   restart  <vmid> [background]  reboot the guest and wait until it answers again;
#                             background: reboot in 5 s, detached (LUM's own container)
#   space    <vmid> [storage] free space: guest_size_kb / guest_avail_kb of / in the guest;
#                             with a storage also storage_type / storage_avail_kb and, to
#                             estimate a backup, last_backup_bytes / guest_used_bytes
#
#   snapshot  <vmid> <name>            create snapshot (name must start with lum_)
#   snapshots <vmid>                   JSON list of the guest's lum_ snapshots
#   prune-snapshots <vmid> <keep>      delete all but the <keep> newest lum_ snapshots
#   delete-snapshot <vmid> <name>      delete one lum_ snapshot
#   rollback  <vmid> <name>            roll back to a lum_ snapshot (stops/starts the guest)
#   backup    <vmid> <storage> <mode>  vzdump with marker note, mode snapshot|suspend|stop
#   prune-backups <vmid> <storage> <keep>  delete all but the <keep> newest marked backups
#   backups   <vmid>                   JSON list of the guest's marked backups on all storages
#   delete-backup  <vmid> <id>         delete one marked backup (id = its ctime)
#   restore-backup <vmid> <id>         restore the guest from a marked backup (stops/starts it)
#
# The manager can only ever touch snapshots named lum_* and backups whose note
# is exactly "lxc-update-manager" - never your own snapshots or backup jobs.
# Containers and VMs tagged "no-lum" are refused completely.

set -euo pipefail

# bump when verbs are added or changed; LUM checks it and asks for a host update
WRAPPER_VERSION=15
WRAPPER_PATH=/usr/local/bin/lxc-update-wrapper
# guests with this Proxmox tag are off limits for LUM (every verb except list/version)
EXCLUDE_TAG="no-lum"
MARKER="lxc-update-manager"

# SSH_ORIGINAL_COMMAND when called via SSH, "$*" for local testing.
read -r -a ARGS <<< "${SSH_ORIGINAL_COMMAND:-$*}"
VERB="${ARGS[0]:-}"
VMID="${ARGS[1]:-}"
NODE="$(hostname)"

# set by require_vmid: pct/lxc for containers, qm/qemu for VMs
TOOL=""
PVE_TYPE=""
GUEST=""

die() { echo "error: $*" >&2; exit 2; }

# cluster nodes, one per line: "name ip online local" (a single host: just itself)
cluster_nodes() {
  local out
  out=$(pvesh get /cluster/status --output-format json 2>/dev/null | perl -MJSON::PP -0 -e '
    my $d = eval { decode_json(<STDIN>) } || []; for (@$d) {
      next unless ($_->{type} // "") eq "node";
      printf "%s %s %d %d\n", $_->{name}, $_->{ip} // "-", $_->{online} ? 1 : 0, $_->{local} ? 1 : 0;
    }' || true)
  [[ -n $out ]] && echo "$out" || echo "$NODE - 1 1"
}

# node a guest lives on, from the cluster-wide resource list (empty if unknown)
guest_node() {
  pvesh get /cluster/resources --type vm --output-format json 2>/dev/null | perl -MJSON::PP -0 -e '
    my $id = shift;
    my $d = eval { decode_json(<STDIN>) } || []; for (@$d) { if (($_->{vmid} // "") eq $id) { print $_->{node}; last } }
  ' "$1" || true
}

# the guest is on another cluster node: run the same verb with the wrapper there
forward_to_owner() {
  local node ip a
  node=$(guest_node "$VMID")
  [[ -n $node && $node != "$NODE" ]] || return 0  # not in the cluster: "unknown vmid" follows
  ip=$(cluster_nodes | awk -v n="$node" '$1 == n && $3 == 1 && $2 != "-" {print $2}')
  [[ -n $ip ]] || die "$VMID is on node $node, which is offline"
  # the arguments go through a remote shell: only plain tokens (LUM never sends more)
  for a in "${ARGS[@]}"; do [[ $a =~ ^[A-Za-z0-9._-]{1,60}$ ]] || die "invalid argument"; done
  exec ssh -o BatchMode=yes -o ConnectTimeout=10 "root@$ip" "LUM_FWD=1 $WRAPPER_PATH ${ARGS[*]}"
}

require_vmid() {
  [[ "$VMID" =~ ^[0-9]{3,9}$ ]] || die "invalid vmid"
  if [[ -z ${LUM_FWD:-} ]] && ! pct config "$VMID" >/dev/null 2>&1 && ! qm config "$VMID" >/dev/null 2>&1; then
    forward_to_owner
  fi
  if pct config "$VMID" >/dev/null 2>&1; then
    TOOL=pct PVE_TYPE=lxc GUEST=container
  elif qm config "$VMID" >/dev/null 2>&1; then
    TOOL=qm PVE_TYPE=qemu GUEST=VM
  else
    die "unknown vmid $VMID"
  fi
  if "$TOOL" config "$VMID" 2>/dev/null | sed -n 's/^tags: //p' | tr ';, ' '\n\n\n' | grep -qix "$EXCLUDE_TAG"; then
    echo "error: $GUEST $VMID is tagged $EXCLUDE_TAG - LUM does not manage it" >&2
    exit 6
  fi
}

is_running() { "$TOOL" status "$VMID" | grep -q running; }

require_running() {
  is_running || { echo "error: $GUEST $VMID not running" >&2; exit 3; }
  if [[ $TOOL == qm ]] && ! qm guest cmd "$VMID" ping >/dev/null 2>&1; then
    echo "error: QEMU guest agent not reachable in VM $VMID - install qemu-guest-agent in the VM and enable 'QEMU Guest Agent' in its Proxmox options" >&2
    exit 5
  fi
}

require_snapname() {
  [[ "$1" =~ ^lum_[0-9_]{1,30}$ ]] || die "invalid snapshot name (must be lum_<digits>)"
}

require_keep() {
  [[ "$1" =~ ^[0-9]{1,3}$ ]] || die "invalid keep count"
}

require_storage() {
  [[ "$1" =~ ^[A-Za-z][A-Za-z0-9_.-]{0,40}$ ]] || die "invalid storage name"
  pvesm status --storage "$1" >/dev/null 2>&1 || die "unknown storage $1"
}

# vzdump backups of $VMID made by LUM (note = marker) on every active backup
# storage, newest first: [{"id": ctime, "volid", "storage", "ctime", "size", "protected"}]
lum_backups_json() {
  local s
  for s in $(pvesm status --content backup 2>/dev/null | awk 'NR>1 && $3=="active" {print $1}'); do
    pvesh get "/nodes/$NODE/storage/$s/content" --content backup --vmid "$VMID" --output-format json 2>/dev/null || true
  done | perl -MJSON::PP -e '
    my $marker = shift;
    my $json = JSON::PP->new;
    local $/; $json->incr_parse(<STDIN> // "");
    my @out;
    while (my $list = eval { $json->incr_parse }) {
      for my $x (@$list) {
        next unless ($x->{notes} // "") =~ /^\Q$marker\E\s*$/;
        my ($storage) = $x->{volid} =~ /^([^:]+):/;
        push @out, { id => $x->{ctime}, volid => $x->{volid}, storage => $storage,
                     ctime => $x->{ctime}, size => $x->{size}, protected => ($x->{protected} ? 1 : 0) };
      }
    }
    print JSON::PP->new->canonical->encode([ sort { $b->{ctime} <=> $a->{ctime} } @out ]);
  ' "$MARKER"
}

# volid (and protected flag) of the marked backup with ctime $1; exactly one must match
lum_backup_by_id() {
  [[ "$1" =~ ^[0-9]{9,11}$ ]] || die "invalid backup id"
  lum_backups_json | perl -MJSON::PP -e '
    my $id = shift; local $/;
    my @m = grep { $_->{ctime} == $id } @{ decode_json(<STDIN>) };
    exit 3 unless @m == 1;
    print "$m[0]{volid} $m[0]{protected}\n";
  ' "$1" || die "no single LUM backup with id $1 for $VMID"
}

# lum_ snapshots of $VMID as JSON, newest first
lum_snapshots_json() {
  pvesh get "/nodes/$NODE/$PVE_TYPE/$VMID/snapshot" --output-format json | perl -MJSON::PP -0 -e '
    my $d = decode_json(<STDIN>);
    my @s = sort { ($b->{snaptime} // 0) <=> ($a->{snaptime} // 0) }
            grep { $_->{name} =~ /^lum_/ } @$d;
    print JSON::PP->new->canonical->encode([ map { { name => $_->{name}, snaptime => $_->{snaptime} } } @s ]);
  '
}

# C.UTF-8 exists in every Debian/Ubuntu guest; the host's own LANG
# (e.g. en_US.UTF-8) usually doesn't, and apt/perl warn about it on every call
guest_env=(env LANG=C.UTF-8 LC_ALL=C.UTF-8)

# run a shell script in the guest: in_guest <timeout-seconds> <script>
# LXC: pct exec (streams). VM: guest agent, output arrives when the command ends.
in_guest() {
  local timeout=$1 script=$2
  if [[ $TOOL == pct ]]; then
    pct exec "$VMID" -- "${guest_env[@]}" sh -c "$script"
    return
  fi
  qm guest exec "$VMID" --timeout "$timeout" -- "${guest_env[@]}" sh -c "$script" | perl -MJSON::PP -0 -e '
    my $raw = <STDIN>;
    my $r = eval { decode_json($raw) } or do { print STDERR "unexpected answer from the guest agent\n"; exit 1 };
    if (!$r->{exited}) {
      print STDERR "still running in the VM after the timeout (guest pid $r->{pid})\n";
      exit 124;
    }
    print $r->{"out-data"} // "";
    print STDERR $r->{"err-data"} // "";
    print STDERR "(output truncated by the guest agent)\n" if $r->{"out-truncated"} || $r->{"err-truncated"};
    exit($r->{exitcode} // 1);
  '
}

case "$VERB" in
  version)
    echo "$WRAPPER_VERSION"
    ;;

  list)
    # containers and VMs of all online nodes in one list (pvesh asks the other
    # nodes itself), templates left out
    for n in $(cluster_nodes | awk '$3 == 1 {print $1}'); do
      for t in lxc qemu; do
        echo "$n $t $(pvesh get "/nodes/$n/$t" --output-format json 2>/dev/null || echo '[]')"
      done
    done | perl -MJSON::PP -ne '
      my ($node, $type, $json) = split / /, $_, 3;
      my $d = eval { decode_json($json) } || []; for my $g (@$d) {
        next if $g->{template};
        $g->{type} = $type;
        $g->{node} = $node;
        push @all, $g;
      }
      END { print JSON::PP->new->canonical->encode(\@all) }
    '
    ;;

  nodes)
    # every node with the version of its wrapper (0 = missing or unreachable)
    cluster_nodes | while read -r name ip online local; do
      v=0
      if [[ $local == 1 ]]; then
        v=$WRAPPER_VERSION
      elif [[ $online == 1 && $ip != "-" ]]; then
        v=$(ssh -o BatchMode=yes -o ConnectTimeout=5 "root@$ip" "$WRAPPER_PATH version" 2>/dev/null </dev/null || true)
      fi
      [[ $v =~ ^[0-9]+$ ]] || v=0
      echo "$name $online $local $v"
    done | perl -MJSON::PP -ne '
      my ($n, $on, $loc, $v) = split;
      push @all, { node => $n, online => $on + 0, local => $loc + 0, wrapper => $v + 0 };
      END { print JSON::PP->new->canonical->encode(\@all) }
    '
    ;;

  host-check)
    # Updates of the Proxmox host itself - read only. No "apt-get update" here: the
    # package lists are the ones Proxmox refreshes every day (pve-daily-update), their
    # age is part of the answer. In a cluster: the node given, through its wrapper.
    TARGET="${ARGS[1]:-$NODE}"
    [[ $TARGET =~ ^[A-Za-z0-9][A-Za-z0-9.-]{0,62}$ ]] || die "invalid node name"
    if [[ $TARGET != "$NODE" ]]; then
      [[ -z ${LUM_FWD:-} ]] || die "this is node $NODE, not $TARGET"
      ip=$(cluster_nodes | awk -v n="$TARGET" '$1 == n && $3 == 1 && $2 != "-" {print $2}')
      [[ -n $ip ]] || die "node $TARGET is unknown or offline"
      exec ssh -o BatchMode=yes -o ConnectTimeout=10 "root@$ip" "LUM_FWD=1 $WRAPPER_PATH host-check $TARGET"
    fi
    newest=$(ls -1 /boot/vmlinuz-* 2>/dev/null | sed 's|^/boot/vmlinuz-||' | sort -V | tail -n 1 || true)
    reboot=0
    [[ -f /var/run/reboot-required ]] && reboot=1
    {
      echo "node=$NODE"
      echo "pve=$(pveversion 2>/dev/null | sed -n 's|^pve-manager/\([^/ ]*\).*|\1|p' || true)"
      echo "kernel=$(uname -r)"
      echo "newest_kernel=$newest"
      echo "reboot_flag=$reboot"
      echo "lists=$(stat -c %Y /var/cache/apt/pkgcache.bin 2>/dev/null || echo 0)"
      LANG=C.UTF-8 LC_ALL=C.UTF-8 apt list --upgradable 2>/dev/null | tail -n +2 | sed 's/^/pkg=/' || true
    } | perl -MJSON::PP -ne '
      chomp; my ($k, $v) = split /=/, $_, 2; next unless defined $v;
      if ($k eq "pkg") { push @{ $r{packages} }, $v } else { $r{$k} = $v }
      END {
        $r{packages} //= [];
        $_ += 0 for @r{qw(reboot_flag lists)};
        print JSON::PP->new->canonical->encode(\%r);
      }
    '
    ;;

  info)
    require_vmid; require_running
    in_guest 120 '
      if command -v apt-get >/dev/null 2>&1; then echo pkg=apt
      elif command -v apk >/dev/null 2>&1; then echo pkg=apk
      else echo pkg=unknown; fi
      # the LUM container itself has an "update" too (marker LUM_SELF_UPDATE) - not an app
      if [ -x /usr/bin/update ] && ! grep -q LUM_SELF_UPDATE /usr/bin/update; then
        echo community=1
        # same lookup order as community-scripts tools/pve/update-apps.sh
        s=$(sed -n -E "s/^[[:space:]]*export[[:space:]]+UPDATE_SCRIPT_NAME=[^a-zA-Z0-9._-]?([a-zA-Z0-9._-]+).*/\1/p" /usr/bin/update | head -n1)
        [ -z "$s" ] && s=$(grep -oE "/ct/[a-zA-Z0-9._-]+\.sh" /usr/bin/update | head -n1 | sed "s|.*/ct/||; s|\.sh$||")
        echo "script=$s"
      else
        echo community=0
      fi
    '
    ;;

  app-version)
    require_vmid; require_running
    APP="${ARGS[2]:-}"
    [[ "$APP" =~ ^[a-z0-9._-]{1,60}$ ]] || die "invalid app name"
    in_guest 60 "cat \"\$HOME/.$APP\" 2>/dev/null || true"
    ;;

  pkg-version)
    # installed version of a pip or npm package (apps updated with pip / npm)
    require_vmid; require_running
    MGR="${ARGS[2]:-}"
    PKG="${ARGS[3]:-}"
    [[ "$MGR" =~ ^(pip|npm)$ ]] || die "invalid package manager"
    [[ "$PKG" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,99}$ ]] || die "invalid package name"
    if [[ $MGR == pip ]]; then
      in_guest 60 "for p in pip3 pip 'python3 -m pip'; do v=\$(\$p show $PKG 2>/dev/null | sed -n 's/^Version: //p'); [ -n \"\$v\" ] && { echo \"\$v\"; exit 0; }; done; true"
    else
      in_guest 60 "npm ls -g --depth=0 $PKG 2>/dev/null | grep -oE '$PKG@[^ ]+' | head -n1 | sed 's/.*@//'; true"
    fi
    ;;

  app-info)
    # apps that update themselves (e.g. "pihole -up") keep their versions in a file of
    # their own - a fixed list, never a path from outside
    require_vmid; require_running
    case "${ARGS[2]:-}" in
      pihole) in_guest 60 'cat /etc/pihole/versions 2>/dev/null; true' ;;
      wgdashboard) in_guest 60 '
        # the running version (what the dashboard shows): [Server] version in wg-dashboard.ini.
        # The source file DashboardConfig.py may already be on a newer version that only
        # takes effect after a restart, so the ini is the one to compare.
        ini=$(find /etc/wgdashboard -maxdepth 3 -name wg-dashboard.ini 2>/dev/null | head -n1)
        v=""
        [ -n "$ini" ] && v=$(sed -n "/^\[Server\]/,/^\[/{s/^version[[:space:]]*=[[:space:]]*//p}" "$ini" | head -n1)
        [ -z "$v" ] && v=$(grep -m1 DashboardVersion /etc/wgdashboard/src/modules/DashboardConfig.py 2>/dev/null)
        echo "$v" | grep -oE "[0-9]+(\.[0-9]+)+" | head -n1 | sed "s/^/version=/"
        true' ;;
      *) die "unknown app for app-info" ;;
    esac
    ;;

  check)
    require_vmid; require_running
    in_guest 600 '
      if command -v apt-get >/dev/null 2>&1; then
        apt-get update -qq >/dev/null 2>&1 || true
        apt list --upgradable 2>/dev/null | tail -n +2
      elif command -v apk >/dev/null 2>&1; then
        apk update -q >/dev/null 2>&1 || true
        apk version -l "<" 2>/dev/null | tail -n +2
      fi
    '
    ;;

  upgrade)
    require_vmid; require_running
    CLEAN="${ARGS[2]:-auto}"
    [[ "$CLEAN" =~ ^(clean|keep|auto)$ ]] || die "invalid cleanup option"
    [[ $TOOL == qm ]] && echo "running in VM $VMID through the QEMU guest agent - the output appears when the update has finished"
    # a failed cleanup only warns: the update itself has succeeded by then
    in_guest 7200 "CLEAN=$CLEAN"'
      free_kb() { df -Pk / | tail -n 1 | awk "{print \$(NF-2)}"; }
      if command -v apt-get >/dev/null 2>&1; then
        export DEBIAN_FRONTEND=noninteractive
        # no changelog reading/mailing during an unattended upgrade
        export APT_LISTCHANGES_FRONTEND=none
        apt-get update &&
        apt-get -y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold dist-upgrade || exit $?
        before=$(free_kb)
        case "$CLEAN" in
          clean) echo "--- cleanup: apt-get autoremove, apt-get clean"
                 { apt-get -y autoremove && apt-get clean; } || echo "--- warning: cleanup failed" ;;
          auto)  apt-get -y autoremove || echo "--- warning: cleanup failed" ;;
        esac
      elif command -v apk >/dev/null 2>&1; then
        apk -U upgrade || exit $?
        before=$(free_kb)
        if [ "$CLEAN" = clean ]; then
          echo "--- cleanup: apk cache clean"
          apk cache clean >/dev/null 2>&1 || true  # fails when no package cache is set up
        fi
      else
        echo "unsupported package manager" >&2; exit 4
      fi
      if [ "$CLEAN" = clean ]; then
        echo "--- cleanup freed $(( ($(free_kb) - before) / 1024 )) MB"
      fi
    ' 2>&1
    ;;

  app-update)
    require_vmid; require_running
    [[ $TOOL == pct ]] || die "app updates are only supported for LXC containers"
    case "${ARGS[2]:-}" in
      wgdashboard)
        # WGDashboard's own updater. Its "update" pulls the new release but does not
        # restart the service, so the old version keeps running - restart afterwards.
        pct exec "$VMID" -- "${guest_env[@]}" sh -c 'cd /etc/wgdashboard/src 2>/dev/null || { echo "WGDashboard not found"; exit 4; }
          echo y | ./wgd.sh update -y && ./wgd.sh restart' </dev/null 2>&1 ;;
      "")
        # PHS_SILENT=1 is the official unattended mode, the same call community-scripts'
        # own update-apps.sh makes. stdin from /dev/null so no prompt can block a run
        # nobody is watching.
        pct exec "$VMID" -- "${guest_env[@]}" sh -c '[ -x /usr/bin/update ] || { echo "no community-scripts update command"; exit 4; }; export PHS_SILENT=1; update' </dev/null 2>&1 ;;
      *) die "unknown app for app-update" ;;
    esac
    ;;

  restart-needed)
    # After an update: does the guest need a restart? Processes that still map a
    # deleted (= replaced) library or binary keep running the old code until they
    # are restarted - the same test needrestart/checkrestart make, without needing
    # them in the guest. A container shares the host kernel, so only VMs are checked
    # for a newer installed kernel.
    require_vmid; require_running
    KERNEL_CHECK=0
    [[ $TOOL == qm ]] && KERNEL_CHECK=1
    in_guest 120 "KERNEL_CHECK=$KERNEL_CHECK"'
      r=0
      [ -f /var/run/reboot-required ] && r=1
      if [ "$KERNEL_CHECK" = 1 ]; then
        new=$(ls -1 /boot/vmlinuz-* 2>/dev/null | sed "s|^/boot/vmlinuz-||" | sort -V | tail -n 1)
        [ -n "$new" ] && [ "$new" != "$(uname -r)" ] && r=1
      fi
      echo "reboot=$r"
      s=""
      for p in /proc/[0-9]*; do
        grep -qE " /(usr/)?(lib|lib32|lib64|libexec|bin|sbin)/[^ ]* \(deleted\)$" "$p/maps" 2>/dev/null || continue
        u=$(sed -n "s|.*/\([^/]*\.service\)$|\1|p" "$p/cgroup" 2>/dev/null | head -n 1)
        [ -z "$u" ] && u=$(tr "\0" " " < "$p/cmdline" 2>/dev/null | cut -d " " -f 1 | sed "s|.*/||")
        [ -n "$u" ] && s="$s $u"
      done
      echo "services=$(for x in $s; do echo "$x"; done | sort -u | tr "\n" " ")"
    '
    ;;

  space)
    require_vmid; require_running
    # counted from the end: the device name may contain spaces
    in_guest 60 'df -Pk / | tail -n 1 | awk "{print \"guest_size_kb=\" \$(NF-4); print \"guest_avail_kb=\" \$(NF-2)}"'
    STORAGE="${ARGS[2]:-}"
    if [[ -n $STORAGE ]]; then
      require_storage "$STORAGE"
      # pvesm status: Name Type Status Total Used Available % (KiB)
      pvesm status --storage "$STORAGE" | awk 'NR==2 {print "storage_type=" $2; print "storage_avail_kb=" $6}'
      # size of the newest LUM backup of this guest (best estimate for the next one)
      echo "last_backup_bytes=$(lum_backups_json | perl -MJSON::PP -0 -e 'my @b = @{ decode_json(<STDIN>) }; print @b ? ($b[0]{size} // 0) : 0')"
      echo "guest_used_bytes=$(pvesh get "/nodes/$NODE/$PVE_TYPE/$VMID/status/current" --output-format json | perl -MJSON::PP -0 -e 'print decode_json(<STDIN>)->{disk} // 0')"
    fi
    ;;

  restart)
    require_vmid
    is_running || die "$GUEST $VMID is not running"
    if [[ "${ARGS[2]:-}" == background ]]; then
      # LUM restarts the container it runs in: this SSH session ends with it. Reboot
      # detached and a few seconds later, so LUM can finish and store the job first.
      setsid sh -c "sleep 5; $TOOL reboot $VMID" >/dev/null 2>&1 </dev/null &
      echo "$GUEST $VMID restarts in 5 seconds"
      exit 0
    fi
    echo "restarting $GUEST $VMID"
    "$TOOL" reboot "$VMID" 2>&1
    # wait until the guest answers again (VM: through the guest agent)
    for _ in $(seq 1 60); do
      if [[ $TOOL == pct ]]; then
        pct exec "$VMID" -- true >/dev/null 2>&1 && break
      else
        qm guest cmd "$VMID" ping >/dev/null 2>&1 && break
      fi
      sleep 2
    done
    echo "restart done"
    ;;

  snapshot)
    require_vmid
    NAME="${ARGS[2]:-}"; require_snapname "$NAME"
    "$TOOL" snapshot "$VMID" "$NAME" --description "created by $MARKER" 2>&1
    ;;

  snapshots)
    require_vmid
    lum_snapshots_json
    ;;

  prune-snapshots)
    require_vmid
    KEEP="${ARGS[2]:-}"; require_keep "$KEEP"
    lum_snapshots_json | perl -MJSON::PP -0 -e '
      my $keep = shift; my @s = @{ decode_json(<STDIN>) };
      print "$_->{name}\n" for @s[$keep .. $#s];
    ' "$KEEP" | while read -r name; do
      "$TOOL" delsnapshot "$VMID" "$name" 2>&1
      echo "deleted snapshot $name"
    done
    ;;

  delete-snapshot)
    require_vmid
    NAME="${ARGS[2]:-}"; require_snapname "$NAME"
    lum_snapshots_json | grep -q "\"$NAME\"" || die "snapshot $NAME does not exist (anymore)"
    "$TOOL" delsnapshot "$VMID" "$NAME" 2>&1
    echo "deleted snapshot $NAME"
    ;;

  rollback)
    require_vmid
    NAME="${ARGS[2]:-}"; require_snapname "$NAME"
    lum_snapshots_json | grep -q "\"$NAME\"" || die "snapshot $NAME does not exist (anymore)"
    WAS_RUNNING=0
    if is_running; then
      WAS_RUNNING=1
      echo "shutting down $GUEST $VMID"
      "$TOOL" shutdown "$VMID" --timeout 120 2>&1 || "$TOOL" stop "$VMID" 2>&1
    fi
    echo "rolling back to $NAME"
    "$TOOL" rollback "$VMID" "$NAME" 2>&1
    if [[ $WAS_RUNNING == 1 ]]; then
      echo "starting $GUEST $VMID"
      "$TOOL" start "$VMID" 2>&1
    fi
    echo "rollback done"
    ;;

  backup)
    require_vmid
    STORAGE="${ARGS[2]:-}"; require_storage "$STORAGE"
    MODE="${ARGS[3]:-snapshot}"
    [[ "$MODE" =~ ^(snapshot|suspend|stop)$ ]] || die "invalid backup mode"
    OPTS=(--storage "$STORAGE" --mode "$MODE" --notes-template "$MARKER")
    # PBS does its own compression and rejects --compress
    TYPE=$(pvesh get "/storage/$STORAGE" --output-format json | perl -MJSON::PP -0 -e 'print decode_json(<STDIN>)->{type}')
    [[ "$TYPE" == "pbs" ]] || OPTS+=(--compress zstd)
    vzdump "$VMID" "${OPTS[@]}" 2>&1
    ;;

  backups)
    require_vmid
    lum_backups_json
    ;;

  delete-backup)
    require_vmid
    read -r VOLID PROTECTED < <(lum_backup_by_id "${ARGS[2]:-}")
    [[ $PROTECTED == 1 ]] && die "backup $VOLID is protected - remove the protection in Proxmox first"
    pvesm free "$VOLID" 2>&1
    echo "deleted backup $VOLID"
    ;;

  restore-backup)
    require_vmid
    read -r VOLID _ < <(lum_backup_by_id "${ARGS[2]:-}")
    WAS_RUNNING=0
    if is_running; then
      WAS_RUNNING=1
      echo "shutting down $GUEST $VMID"
      "$TOOL" shutdown "$VMID" --timeout 120 2>&1 || "$TOOL" stop "$VMID" 2>&1
    fi
    echo "restoring $GUEST $VMID from $VOLID"
    if [[ $TOOL == pct ]]; then
      # keep today's storage and privilege level: pct restore would default to
      # storage "local" and a privileged container
      CONF=$(pct config "$VMID")
      ROOT_STORAGE=$(sed -n 's/^rootfs: \([^:,]*\):.*/\1/p' <<<"$CONF")
      UNPRIV=$(sed -n 's/^unprivileged: //p' <<<"$CONF")
      pct restore "$VMID" "$VOLID" --force 1 --storage "${ROOT_STORAGE:-local-lvm}" --unprivileged "${UNPRIV:-0}" 2>&1
    else
      # VM disks go back to their original storages
      qmrestore "$VOLID" "$VMID" --force 1 2>&1
    fi
    if [[ $WAS_RUNNING == 1 ]]; then
      echo "starting $GUEST $VMID"
      "$TOOL" start "$VMID" 2>&1
    fi
    echo "restore done"
    ;;

  prune-backups)
    require_vmid
    STORAGE="${ARGS[2]:-}"; require_storage "$STORAGE"
    KEEP="${ARGS[3]:-}"; require_keep "$KEEP"
    pvesh get "/nodes/$NODE/storage/$STORAGE/content" --content backup --vmid "$VMID" --output-format json |
    perl -MJSON::PP -0 -e '
      my ($keep, $marker) = @ARGV;
      my @b = sort { $b->{ctime} <=> $a->{ctime} }
              grep { ($_->{notes} // "") =~ /^\Q$marker\E\s*$/ && !$_->{protected} } @{ decode_json(<STDIN>) };
      print "$_->{volid}\n" for @b[$keep .. $#b];
    ' "$KEEP" "$MARKER" | while read -r volid; do
      pvesm free "$volid" 2>&1
      echo "deleted backup $volid"
    done
    ;;

  *)
    die "verb not allowed: '$VERB'"
    ;;
esac
