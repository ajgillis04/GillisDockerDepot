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

# Containers that share another container's network (e.g. behind Gluetun): does the
# network owner still exist, and do they still have a VPN route (tun*/wg*)?
echo "@@vpnroutes"
[ -n "$IDS" ] && d inspect --format '{{.Name}} {{.HostConfig.NetworkMode}} {{.State.Status}}' $IDS | while read -r name mode status; do
  case "$mode" in container:*) ;; *) continue ;; esac
  [ "$status" = running ] || continue
  owner=${mode#container:}
  ostate=$(d inspect --format '{{.State.Status}}' "$owner" 2>/dev/null)
  ifaces=$(d exec "${name#/}" cat /proc/net/route 2>/dev/null | awk 'NR>1 {print $1}' | sort -u | tr '\n' ',')
  echo "${name#/} ${ostate:-missing} ${ifaces:-none}"
done
echo "@@end"

if [ "$ROLE" = nas ]; then
  REPO=$(cd "$(dirname "$0")/../.." && pwd)
  # Weekly backups: "<name> <mtime epoch> <detail>"
  echo "@@backups"
  f=/share/Backups/GillisNAS/Docker/GillisDockerDepot/backup_log.txt
  [ -f "$f" ] && echo "container $(stat -c %Y "$f") $(grep -o 'Script exited with status [0-9]*' "$f" | tail -1 | awk '{print $NF}') $(grep -o 'Failures detected: [0-9]*' "$f" | tail -1 | awk '{print $NF}')"
  f=/share/homes/GilAdmin/UserPhotosBackToMainPhotos.log
  [ -f "$f" ] && echo "photos $(stat -c %Y "$f") $(grep -c 'Run completed' "$f") $(grep -c 'ERROR' "$f")"
  f=/share/homes/GilAdmin/offline-backup.status   # written by scripts/offline-usb-backup.sh
  [ -f "$f" ] && echo "offline $(awk '{print $2}' "$f") $(cut -d' ' -f1 "$f") $(cut -d' ' -f3- "$f" | tr ' ' '_')"
  n=$(ls -t "$REPO"/appdata/homeassistant/config/backups/*.tar 2>/dev/null | head -1)
  [ -n "$n" ] && echo "homeassistant $(stat -c %Y "$n") $(basename "$n")"
  # Hybrid Backup Sync jobs: newest run folder and skipped-file count from its report.
  for j in /share/CACHEDEV1_DATA/.qpkg/HybridBackup/data/system/nas/*/; do
    last=$(ls -d "$j"20* 2>/dev/null | sort | tail -1)
    [ -n "$last" ] || continue
    csv="$last/Filtered and Skipped files.CSV"
    name=$(head -1 "$csv" 2>/dev/null | sed -n 's/^\[\(.*\)\].*/\1/p' | tr ' ' '_')
    skipped=$(grep -o 'Skipped files:[0-9]*' "$csv" 2>/dev/null | cut -d: -f2)
    first=$(grep ',Skipped,' "$csv" 2>/dev/null | head -1 | cut -c1-200 | tr ' ' '_')
    echo "hbs:${name:-$(basename "$j")} $(stat -c %Y "$last") ${skipped:-0} ${first}"
  done
  echo "@@end"

  # Syncthing (off-site copy): the API key stays inside the container.
  ST=$(d ps --format '{{.Names}}' | grep '^syncthing\.' | head -1)
  if [ -n "$ST" ]; then
    echo "@@syncthing"
    d exec -u abc "$ST" sh -c '
      K=$(sed -n "s:.*<apikey>\(.*\)</apikey>.*:\1:p" /config/config.xml)
      A() { curl -s -m 60 -H "X-API-Key: $K" "http://localhost:8384/$1" | tr -d "\n"; }
      MY=$(A rest/system/status | sed -n "s/.*\"myID\": *\"\([^\"]*\)\".*/\1/p")
      echo "me ${MY%%-*}"
      echo "connections $(A rest/system/connections)"
      echo "stats $(A rest/stats/device)"
      for f in $(A rest/config/folders | grep -o "\"id\": *\"[^\"]*\"" | cut -d\" -f4); do
        cfg=$(A "rest/config/folders/$f")
        type=$(echo "$cfg" | grep -o "\"type\": *\"[^\"]*\"" | head -1 | cut -d\" -f4)
        echo "folder $f $type $(A "rest/db/status?folder=$f")"
        for dev in $(echo "$cfg" | grep -o "\"deviceID\": *\"[^\"]*\"" | cut -d\" -f4); do
          [ "$dev" = "$MY" ] && continue
          echo "completion $f ${dev%%-*} $(A "rest/db/completion?folder=$f&device=$dev")"
        done
      done'
    echo "@@end"
  fi

  echo "@@cronphp"
  ps 2>/dev/null | grep -c '[c]ron\.php'
  echo "@@end"
fi
