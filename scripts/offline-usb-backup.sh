#!/bin/sh
# ***********************************************************************************
# Offline USB backup: once a month, reconnect a USB drive that is kept disconnected,
# copy the irreplaceable data to a dated snapshot on it, then unmount and disconnect it.
# Ransomware that encrypts every mounted share can't see a drive that isn't there.
#
# - Snapshots: rsync --link-dest, so unchanged files are stored once (hard links).
#   KEEP snapshots are kept. The drive must be EXT4.
# - Ransomware guard: before copying, it counts how many files in the GUARD sources
#   changed since the last snapshot. Above GUARD_PCT % it copies nothing, disconnects
#   the drive and sends a critical (phone) alert.
# - The drive is found by its USB serial number and must hold the marker file
#   .offline-backup-target (created on the first run, only if the drive is empty).
# - Disconnect = umount, then /sys/bus/usb/devices/<port>/authorized = 0; connect = 1.
# - Status for monitoring: STATUS_FILE gets "ok|failed|blocked <epoch> <detail>".
#
# Config: /share/homes/GilAdmin/.offline-backup.conf (mode 600), shell variables:
#   USB_SERIAL="..."         full serial (cat /sys/bus/usb/devices/*/serial)
#   SOURCES="/share/Media/Photos /share/homes ..."
#   GUARD="/share/Media/Photos /share/homes"   sources that should rarely change
#   WEBHOOK_URL="http://.../api/webhook/..."   HA machine-health webhook
#   KEEP=3  GUARD_PCT=20
#
# Usage (as root): offline-usb-backup.sh [run|check|connect|disconnect]
#   check: find the drive and report, change nothing.
# Cron (root): 0 10 1 * * /share/Docker/GillisDockerDepot/scripts/offline-usb-backup.sh run
# ***********************************************************************************
CONF="${OFFLINE_BACKUP_CONF:-/share/homes/GilAdmin/.offline-backup.conf}"
KEEP=3
GUARD_PCT=20
STATUS_FILE=/share/homes/GilAdmin/offline-backup.status
LOG=/share/homes/GilAdmin/offline-backup.log
[ -r "$CONF" ] && . "$CONF"
MODE="${1:-check}"
PATH=/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:/opt/bin

log() { echo "$(date '+%F %T') $*" | tee -a "$LOG"; }
status() { echo "$1 $(date +%s) $2" > "$STATUS_FILE"; }
alert() { # level title message
  [ -n "$WEBHOOK_URL" ] || return 0
  msg=$(printf '%s' "$3" | sed 's/\\/\\\\/g; s/"/\\"/g')
  curl -s -m 15 -X POST -H 'Content-Type: application/json' \
    -d "{\"host\":\"GillisNAS\",\"level\":\"$1\",\"title\":\"$2\",\"message\":\"$msg\"}" \
    "$WEBHOOK_URL" > /dev/null 2>&1
}
fail() { log "FAILED: $*"; status failed "$*"; alert normal "Offline backup failed" "$*"; disconnect; exit 1; }

usb_port() { # the USB device directory name (e.g. 2-3) whose serial matches
  for d in /sys/bus/usb/devices/*; do
    [ -f "$d/serial" ] && [ "$(cat "$d/serial")" = "$USB_SERIAL" ] && { basename "$d"; return 0; }
  done
  return 1
}
block_dev() { # sdX attached through that USB device, if connected
  p=$(usb_port) || return 1
  for b in /sys/block/sd*; do
    case "$(readlink -f "$b/device")" in */"$p"/"$p":*) basename "$b"; return 0 ;; esac
  done
  return 1
}
mount_point() {
  dev=$(block_dev) || return 1
  awk -v d="/dev/$dev" 'index($1, d) == 1 && $2 ~ /^\/share\/external\// {print $2; exit}' /proc/mounts
}

connect() {
  [ -n "$USB_SERIAL" ] || fail "USB_SERIAL is not set in $CONF"
  mp=$(mount_point) && [ -n "$mp" ] && return 0
  # A disconnected drive (authorized=0) still lists its serial, so find its port the same way.
  p=$(usb_port) || fail "no USB device with serial $USB_SERIAL (unplugged?)"
  [ "$(cat "/sys/bus/usb/devices/$p/authorized")" = 1 ] || echo 1 > "/sys/bus/usb/devices/$p/authorized"
  i=0
  while [ $i -lt 120 ]; do
    mp=$(mount_point) && [ -n "$mp" ] && return 0
    sleep 2; i=$((i + 2))
  done
  fail "the drive on USB $p did not mount within 2 minutes"
}

disconnect() {
  sync
  mp=$(mount_point)
  if [ -n "$mp" ]; then
    umount "$mp" 2>/dev/null || { sleep 10; umount "$mp" 2>/dev/null; } || { log "could not unmount $mp"; return 1; }
  fi
  p=$(usb_port) && echo 0 > "/sys/bus/usb/devices/$p/authorized" 2>/dev/null
  sleep 2
  if [ -n "$(mount_point)" ]; then log "the drive is still mounted"; return 1; fi
  log "drive disconnected (USB ${p:-?})"
}

case "$MODE" in
  check)
    p=$(usb_port) && echo "USB port: $p" || echo "USB device with serial not found"
    [ -n "$p" ] && { [ "$(cat "/sys/bus/usb/devices/$p/authorized")" = 1 ] && echo "connected" || echo "disconnected (authorized=0)"; }
    echo "block: $(block_dev)  mount: $(mount_point)"
    mp=$(mount_point); [ -n "$mp" ] && { ls -a "$mp"; df -h "$mp" | tail -1; awk -v m="$mp" '$2==m {print "fs:", $3}' /proc/mounts; }
    exit 0 ;;
  connect) connect; echo "mounted at $mp"; exit 0 ;;
  disconnect) disconnect; exit $? ;;
  run) ;;
  *) echo "usage: $0 [run|check|connect|disconnect]"; exit 2 ;;
esac

log "start"
connect
fs=$(awk -v m="$mp" '$2==m {print $3; exit}' /proc/mounts)
[ "$fs" = ext4 ] || fail "the drive at $mp is $fs, not ext4 (hard-link snapshots need ext4)"

# First use: an empty ext4 drive (only lost+found) with the right serial gets the marker.
if [ ! -f "$mp/.offline-backup-target" ]; then
  other=$(ls -A "$mp" | grep -vE '^(lost\+found|\.@.*|@Recently-Snapshot)$' | head -1)
  if [ -z "$other" ]; then
    date > "$mp/.offline-backup-target"; mkdir -p "$mp/snapshots"; log "marked new, empty drive at $mp"
  else
    fail "the drive at $mp is not empty and has no .offline-backup-target marker (found '$other'); not writing to it"
  fi
fi

SNAPS="$mp/snapshots"
last=$(ls -d "$SNAPS"/20* 2>/dev/null | sort | tail -1)
new="$SNAPS/$(date +%F)"
[ "$last" = "$new" ] && fail "a snapshot for today already exists"

# Ransomware guard: share of files that changed since the last snapshot.
if [ -n "$last" ]; then
  total=0; changed=0
  for s in $GUARD; do
    name=$(echo "$s" | sed 's#^/share/##; s#/#_#g')
    [ -d "$last/$name" ] || continue
    t=$(find "$s" -type f ! -path '*/.@__thumb/*' ! -path '*/@Recently-Snapshot/*' 2>/dev/null | wc -l)
    c=$(rsync -a --dry-run --itemize-changes --exclude='.@__thumb/' --exclude='@Recently-Snapshot/' \
          --compare-dest="$last/$name/" "$s/" "$new.guard/" 2>/dev/null | grep -c '^>f')
    total=$((total + t)); changed=$((changed + c))
  done
  rm -rf "$new.guard"
  if [ "$total" -gt 1000 ] && [ $((changed * 100 / total)) -ge "$GUARD_PCT" ]; then
    detail="$changed of $total files in $GUARD changed since $(basename "$last"). That looks like encrypted files, so nothing was copied and the drive was disconnected. Check the NAS for ransomware before running it again."
    log "BLOCKED: $detail"; status blocked "$changed/$total changed"
    alert critical "Offline backup blocked: possible ransomware" "$detail"
    disconnect; exit 1
  fi
  log "guard: $changed of $total files changed"
fi

mkdir -p "$new.partial"
errors=""
for s in $SOURCES; do
  name=$(echo "$s" | sed 's#^/share/##; s#/#_#g')
  link=""; [ -n "$last" ] && [ -d "$last/$name" ] && link="--link-dest=$last/$name/"
  log "copying $s"
  rsync -aH --delete --exclude='.@__thumb/' --exclude='@Recently-Snapshot/' --exclude='.@upload_cache/' \
    --exclude='.streams/' $link "$s/" "$new.partial/$name/" >> "$LOG" 2>&1
  rc=$?
  [ $rc = 0 ] || [ $rc = 24 ] || errors="$errors $s(rsync $rc)"
done
mv "$new.partial" "$new"

# Keep the newest KEEP snapshots.
n=$(ls -d "$SNAPS"/20* 2>/dev/null | wc -l)
ls -d "$SNAPS"/20* 2>/dev/null | sort | head -n $((n > KEEP ? n - KEEP : 0)) | while read -r old; do
  log "removing old snapshot $(basename "$old")"; rm -rf "$old"
done
used=$(df -h "$mp" | awk 'NR==2 {print $3 " used, " $4 " free"}')
disconnect || errors="$errors disconnect"

if [ -n "$errors" ]; then
  status failed "snapshot $(basename "$new") with errors:$errors"
  alert normal "Offline backup had errors" "Snapshot $(basename "$new") finished with errors:$errors. Drive: $used. Log: $LOG"
  exit 1
fi
status ok "snapshot $(basename "$new"), $used"
alert low "Offline backup done" "Snapshot $(basename "$new"), drive $used."
log "done: $(basename "$new"), $used"
