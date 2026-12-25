#!/bin/sh

# Adjust these paths and email before using in production
LOG="/path/to/logs/UserPhotosBackToMainPhotos.log"
MAILTO="your_email@example.com"
DELETE_OLD=no   # yes = delete Nextcloud copies older than 3 years that are identical in the library
ERRORS=0

# Reset log at start of run and add timestamp header
echo "=== Run started $(date '+%Y-%m-%d %H:%M:%S') ===" > "$LOG"

sync_photos() {
  USER=$1
  SRC="/path/to/nextcloud/$USER/Photos/"
  DEST="/path/to/media/Photos/"

  if [ -d "$SRC" ]; then
    # Copy without the Nextcloud owner. Run as root, rsync -a would keep the user's
    # ownership and leave that account able to write to the library. Older rsync (3.0.x)
    # has no --chown, so new items are listed and given to the library owner afterwards.
    LIB_OWNER="libraryadmin:administrators"
    NEWLIST="/tmp/UserPhotosBackToMainPhotos.$USER.new"
    rsync -a --no-o --no-g --chmod=Du=rwx,Dg=rwx,Do=rx,Fu=rw,Fg=rw,Fo=r --ignore-existing \
      --exclude='*/.@__thumb/' --out-format='%n' "$SRC" "$DEST" > "$NEWLIST"
    RC=$?
    grep -v '^\./$' "$NEWLIST" | while read -r ITEM; do
      chown "$LIB_OWNER" "$DEST$ITEM"
    done
    echo "$(date '+%Y-%m-%d %H:%M:%S') Copied $(grep -vc '^\./$' "$NEWLIST") new items for $USER" >> "$LOG"
    rm -f "$NEWLIST"

    if [ $RC -ne 0 ]; then
      echo "$(date '+%Y-%m-%d %H:%M:%S') ERROR during rsync for $SRC" >> "$LOG"
      ERRORS=1
    fi

    # Files older than 3 years: delete the Nextcloud copy only when the library holds an
    # identical copy (byte-for-byte, cmp). Until DELETE_OLD=yes it only lists what it would delete.
    OLDFLAG="/tmp/UserPhotosBackToMainPhotos.$USER.oldflag"
    rm -f "$OLDFLAG"
    find "$SRC" -type f -mtime +1095 ! -path "*/.@__thumb/*" 2>/dev/null | while read -r FILE; do
      RELPATH="${FILE#$SRC}"   # QNAP has no realpath; SRC ends in /
      TARGET="$DEST$RELPATH"
      if [ -f "$TARGET" ] && cmp -s "$FILE" "$TARGET"; then
        if [ "$DELETE_OLD" = yes ]; then
          rm "$FILE"
          echo "$(date '+%Y-%m-%d %H:%M:%S') Deleted old file (identical copy in library): $FILE" >> "$LOG"
        else
          echo "$(date '+%Y-%m-%d %H:%M:%S') Would delete (identical copy in library): $FILE" >> "$LOG"
        fi
      else
        echo "$(date '+%Y-%m-%d %H:%M:%S') OLD file not in DEST (missing or different): $FILE" >> "$LOG"
        # This loop runs in a subshell (find | while), so setting ERRORS here would be lost.
        touch "$OLDFLAG"
      fi
    done
    [ -f "$OLDFLAG" ] && ERRORS=1
    rm -f "$OLDFLAG"

    # Clean up empty year/month dirs
    find "$SRC" -type d -empty ! -path "*/.@__thumb/*" -exec rmdir {} \; -print 2>/dev/null >> "$LOG"

  else
    echo "$(date '+%Y-%m-%d %H:%M:%S') Skipped $SRC (no photos dir)" >> "$LOG"
  fi
}

# Enabled users (replace with actual usernames)
sync_photos user1
# sync_photos user2
# sync_photos user3
# sync_photos user4

echo "=== Run completed $(date '+%Y-%m-%d %H:%M:%S') ===" >> "$LOG"

# Send one email at the end if any errors or unmatched old files were found
if [ $ERRORS -ne 0 ]; then
  mail -s "Photo Sync Issues Detected" "$MAILTO" < "$LOG"
fi
