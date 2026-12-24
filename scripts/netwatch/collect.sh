#!/bin/sh
# ***********************************************************************************
# Netwatch collector: prints a read-only health report for the Netwatch monitor.
# It is meant to run only through a forced-command SSH key in authorized_keys, e.g.
#   restrict,command="sh /path/to/GillisDockerDepot/scripts/netwatch/collect.sh pi" ssh-ed25519 AAAA... netwatch
# The caller can't choose the command or pass input. Nothing here changes anything.
# Roles: pi (Pi-hole replica: nebula-sync + gravity cron), nas (DHCP leases),
#        brainiac (Vaultwarden standby sync), generic. All roles: containers, disk, RAID.
# ***********************************************************************************
ROLE="${1:-generic}"
PATH=/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:/opt/bin
DOCKER=docker
QNAP_DOCKER=/share/CACHEDEV1_DATA/.qpkg/container-station/bin/docker
[ -x "$QNAP_DOCKER" ] && DOCKER="$QNAP_DOCKER"
# QNAP's default docker config dir isn't readable by GilAdmin; use an empty one.
DOCKER_CONFIG="${TMPDIR:-/tmp}/netwatch-docker-config"
mkdir -p "$DOCKER_CONFIG" 2>/dev/null
export DOCKER_CONFIG

d() { "$DOCKER" "$@" 2>/dev/null; }

echo "@@role $ROLE"
echo "@@time $(date +%s)"

FMT='{{.Name}}|{{.State.Status}}|{{if .State.Health}}{{.State.Health.Status}}{{end}}|{{.RestartCount}}|{{.HostConfig.RestartPolicy.Name}}|{{.State.ExitCode}}'
echo "@@containers"
IDS=$(d ps -aq)
[ -n "$IDS" ] && d inspect --format "$FMT" $IDS
echo "@@end"

# Last log lines of containers that look broken, for the explanation.
echo "@@logs"
[ -n "$IDS" ] && d inspect --format "$FMT" $IDS | while IFS='|' read -r name status health restarts policy code; do
  name=${name#/}
  bad=
  [ "$status" = restarting ] && bad=1
  [ "$health" = unhealthy ] && [ "$status" = running ] && bad=1
  if [ "$status" = exited ]; then
    case "$code" in 0|137|143) ;; *) bad=1 ;; esac
  fi
  if [ -n "$bad" ]; then
    echo "## $name"
    "$DOCKER" logs --tail 20 "$name" 2>&1 | cut -c1-300
  fi
done
echo "@@end"

echo "@@df"
case "$ROLE" in
  nas) df -P 2>/dev/null | grep -E 'CACHEDEV[0-9]+_DATA$' ;;
  *)   df -P 2>/dev/null | grep '^/dev/' | grep -v '^/dev/loop' ;;
esac
echo "@@end"

PIHOLE=$(d ps --format '{{.Names}}' | grep '^pihole\.' | head -1)

if [ "$ROLE" = pi ]; then
  NEBULA=$(d ps -a --format '{{.Names}}' | grep '^nebula-sync' | head -1)
  echo "@@nebula"
  [ -n "$NEBULA" ] && "$DOCKER" logs --since 30h "$NEBULA" 2>&1 | grep 'Sync completed' | tail -1
  echo "@@end"
  echo "@@gravitylog"
  tail -n 1 "$HOME/pihole-update-primary-gravity.log" 2>/dev/null
  echo "@@end"
fi

if [ "$ROLE" = brainiac ]; then
  REPO=$(cd "$(dirname "$0")/../.." && pwd)
  echo "@@vwsync"
  tail -n 3 "$REPO/appdata/_backups/vaultwarden/sync.log" 2>/dev/null
  echo "@@end"
fi

if [ -r /proc/mdstat ]; then
  echo "@@mdstat"
  cat /proc/mdstat
  echo "@@end"
fi

if [ "$ROLE" = nas ] && [ -n "$PIHOLE" ]; then
  echo "@@leases"
  d exec "$PIHOLE" cat /etc/pihole/dhcp.leases
  echo "@@end"
  echo "@@reservations"
  d exec "$PIHOLE" pihole-FTL --config dhcp.hosts
  echo "@@end"
fi
