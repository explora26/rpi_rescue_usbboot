#!/bin/bash
# RPi USB Rescue: auto-flash target image to /dev/mmcblk0
# Workflow: wait for SD card insertion -> countdown -> flash -> halt
set -uo pipefail

TARGET_DEV=/dev/mmcblk0
IMG_PATH=/opt/rescue/target.img
IMG_XZ_PATH=/opt/rescue/target.img.xz
LOG=/var/log/rpi-rescue.log
COUNTDOWN=10
SD_SETTLE_SEC=3

# --- output: log file + /dev/tty1 (HDMI) + journal (via systemd stdout) ---
exec > >(tee -a "$LOG" /dev/tty1 2>/dev/null) 2>&1

# Boot indicator in journal (always recorded even if later steps fail silently)
echo "[$(date '+%F %T')] rpi-rescue.service started" | systemd-cat -t rpi-rescue 2>/dev/null || true

led_set() {
    local trigger="$1"
    for led in /sys/class/leds/ACT /sys/class/leds/led0; do
        [ -d "$led" ] || continue
        echo "$trigger" > "$led/trigger" 2>/dev/null || true
        if [ "$trigger" = "timer" ] && [ $# -ge 3 ]; then
            echo "$2" > "$led/delay_on" 2>/dev/null || true
            echo "$3" > "$led/delay_off" 2>/dev/null || true
        fi
        return 0
    done
}

fail() {
    echo ""
    echo "######################################"
    echo "#  FAILED: $*"
    echo "######################################"
    led_set timer 100 100   # fast blink = error
    sleep 3600
    exit 1
}

printf '\033c'   # ANSI clear (does not depend on isatty)
echo "============================================="
echo "        RPi4 USB Rescue System"
echo "============================================="
echo ""
echo "(To abort: unplug power. To debug: ssh rescue@<ip>, password 'rescue')"
echo ""

# --- 1. Locate target image on USB ---
if [ -f "$IMG_XZ_PATH" ]; then
    SRC="$IMG_XZ_PATH"
    SRC_KIND="xz"
elif [ -f "$IMG_PATH" ]; then
    SRC="$IMG_PATH"
    SRC_KIND="raw"
else
    fail "no target image found (expected $IMG_XZ_PATH or $IMG_PATH on USB)"
fi

SRC_MB=$(awk "BEGIN{printf \"%.0f\", $(stat -c%s "$SRC")/1024/1024}")
echo "Target image: $SRC (${SRC_MB} MB on USB, $SRC_KIND)"
echo ""

# --- 2. Wait for SD card insertion ---
if [ -b "$TARGET_DEV" ]; then
    echo "SD card already inserted: $TARGET_DEV"
else
    echo ">>> Please insert the target SD card now."
    echo "    Waiting for $TARGET_DEV ..."
    led_set timer 100 1900   # brief flash every 2s = waiting for SD
    secs=0
    while [ ! -b "$TARGET_DEV" ]; do
        sleep 1
        secs=$((secs + 1))
        if [ $((secs % 5)) -eq 0 ]; then
            printf "    ...still waiting (%ds)\n" "$secs"
        fi
    done
    echo ""
    echo ">>> SD card detected after ${secs}s. Letting kernel settle..."
    sleep "$SD_SETTLE_SEC"
fi

# --- 3. Sanity checks ---
[ -b "$TARGET_DEV" ] || fail "$TARGET_DEV disappeared after detection"

SD_SIZE=$(blockdev --getsize64 "$TARGET_DEV")
[ -n "$SD_SIZE" ] && [ "$SD_SIZE" -gt 0 ] || fail "could not read SD card size"

if [ "$SRC_KIND" = "xz" ]; then
    UNCOMP=$(xz --robot --list "$SRC" 2>/dev/null | awk '/^totals/ {print $5}')
else
    UNCOMP=$(stat -c%s "$SRC")
fi

if [ -n "$UNCOMP" ] && [ "$UNCOMP" -gt "$SD_SIZE" ]; then
    fail "image (${UNCOMP} bytes uncompressed) is larger than SD card (${SD_SIZE} bytes)"
fi

SD_GB=$(awk "BEGIN{printf \"%.1f\", $SD_SIZE/1024/1024/1024}")
echo "SD card:      $TARGET_DEV (${SD_GB} GB)"
echo ""
echo "============================================="
echo " About to ERASE and OVERWRITE the SD card."
echo " Last chance to abort: unplug power within ${COUNTDOWN}s."
echo "============================================="
echo ""

# --- 4. Countdown (Ctrl+C is blocked; only power cut aborts) ---
led_set timer 500 500
trap '' INT TERM

for ((i=COUNTDOWN; i>0; i--)); do
    printf "\r  Flashing in %2d seconds... " "$i"
    sleep 1
done
echo ""
echo ""

# --- 5. Flash ---
led_set heartbeat
trap - INT TERM

START=$(date +%s)
echo ">>> Flashing $SRC -> $TARGET_DEV ..."
if [ "$SRC_KIND" = "xz" ]; then
    if ! xz -dc "$SRC" | dd of="$TARGET_DEV" bs=4M conv=fsync iflag=fullblock oflag=direct status=progress; then
        fail "dd write failed"
    fi
else
    if ! dd if="$SRC" of="$TARGET_DEV" bs=4M conv=fsync iflag=fullblock oflag=direct status=progress; then
        fail "dd write failed"
    fi
fi
sync
blockdev --flushbufs "$TARGET_DEV" 2>/dev/null || true
END=$(date +%s)

echo ""
echo "============================================="
echo " DONE! Flash took $((END - START)) seconds."
echo "============================================="
echo ""
echo "  1. Unplug the USB drive"
echo "  2. Power off, then power back on"
echo "  3. The Pi will boot from the freshly written SD card"
echo ""

# Slow blink (1 Hz) = done, safe to remove
led_set timer 1000 1000

# Auto power off after 60s so the user has time to read the screen
sleep 60
halt -p
