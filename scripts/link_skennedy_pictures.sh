#!/bin/sh
# Nightly: hard-link new photos from Susan's Documents\Pictures into Media\Photos.
# Adds only; never deletes or overwrites. Same disk, so links use no extra space.
# Set up 2026-12-20. Run as admin from /etc/config/crontab.
SRC=/share/CACHEDEV2_DATA/homes/skennedy/Documents/Pictures
DST=/share/CACHEDEV2_DATA/Media/Photos
LOG=/share/homes/KenAdmin/logs/link_skennedy_pictures.log
D=/share/CACHEDEV1_DATA/.qpkg/container-station/bin/docker
IMG=lscr.io/linuxserver/syncthing:latest
mkdir -p "$(dirname "$LOG")"
[ -d "$SRC" ] && [ -d "$DST" ] || { echo "$(date '+%F %T') missing $SRC or $DST" >> "$LOG"; exit 1; }
before=$(find "$DST" -type f | wc -l)
$D run --rm --user 0:0 --entrypoint sh -v /share/CACHEDEV2_DATA:/v "$IMG" \
  -c 'cp -aln /v/homes/skennedy/Documents/Pictures/. /v/Media/Photos/' >> "$LOG" 2>&1
rc=$?
after=$(find "$DST" -type f | wc -l)
echo "$(date '+%F %T') rc=$rc files $before -> $after (+$((after-before)))" >> "$LOG"
