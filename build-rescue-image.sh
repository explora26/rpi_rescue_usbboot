#!/bin/bash
# build-rescue-image.sh — 在電腦上製作 RPi4 USB 救援 image
#
# 不直接寫 USB. 產出一個 .img 檔, 你自己用 dd / RPi Imager / Etcher
# 燒到隨身碟. 比起直接寫 USB 更穩 (沒有慢速 USB I/O / partprobe 卡住的問題).
#
# 用法:
#   sudo ./build-rescue-image.sh [OPTIONS] [target-image]
#
# 選項:
#   -s, --size SIZE      Image 容量, 接受 G/M (預設 15G)
#                        產出 USB 必須 ≥ 此大小
#   -o, --output PATH    輸出檔路徑 (預設 ./rescue-usb.img)
#   --compress           做完後 xz 壓縮成 .img.xz
#   -h, --help           顯示說明
#
# 參數:
#   target-image         [選填] 要燒到 SD 卡的目標 image (.img 或 .img.xz)
#                        未提供則先把救援 image 做出來, 之後再 mount loop
#                        補進去 (見輸出說明)
#
# 範例:
#   sudo ./build-rescue-image.sh
#   sudo ./build-rescue-image.sh -s 8G -o ~/rescue.img
#   sudo ./build-rescue-image.sh --compress ~/Downloads/myproject.img.xz
#   sudo ./build-rescue-image.sh -s 32G ~/Downloads/big.img

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RESCUE_SRC="$SCRIPT_DIR/rescue"

OUTPUT="rescue-usb.img"
SIZE="15G"
COMPRESS=0
TARGET_IMG=""

usage() {
    sed -n '2,/^set -euo/p' "$0" | sed 's/^# \?//' | head -n -1
    exit 1
}

while [ $# -gt 0 ]; do
    case "$1" in
        -s|--size)    SIZE="$2"; shift ;;
        -o|--output)  OUTPUT="$2"; shift ;;
        --compress)   COMPRESS=1 ;;
        -h|--help)    usage ;;
        -*) echo "未知選項: $1" >&2; exit 1 ;;
        *)
            if [ -z "$TARGET_IMG" ]; then TARGET_IMG="$1"
            else echo "多餘參數: $1" >&2; exit 1
            fi
            ;;
    esac
    shift
done

[ "$EUID" -eq 0 ] || { echo "需要 root: sudo $0 $*" >&2; exit 1; }

# ---- validate args ----
if ! [[ "$SIZE" =~ ^[0-9]+[KMGTkmgt]?$ ]]; then
    echo "錯誤: --size 格式錯誤: $SIZE (例: 15G, 8000M)" >&2
    exit 1
fi

if [ -n "$TARGET_IMG" ] && [ ! -f "$TARGET_IMG" ]; then
    echo "錯誤: target image 不存在: $TARGET_IMG" >&2
    exit 1
fi

[ -d "$RESCUE_SRC" ] || { echo "錯誤: 找不到 $RESCUE_SRC" >&2; exit 1; }

# 解析輸出路徑 (相對於 sudo 呼叫前的 PWD)
if [[ "$OUTPUT" != /* ]]; then
    OUTPUT="${PWD}/$OUTPUT"
fi
OUTPUT_DIR=$(dirname "$OUTPUT")
[ -d "$OUTPUT_DIR" ] || { echo "錯誤: 輸出目錄不存在: $OUTPUT_DIR" >&2; exit 1; }

if [ -e "$OUTPUT" ]; then
    read -r -p "$OUTPUT 已存在, 覆蓋? (yes/no): " C
    [ "$C" = "yes" ] || { echo "已取消"; exit 1; }
    rm -f "$OUTPUT" "${OUTPUT}.xz"
fi

# ---- ownership helper (容器內用 HOST_UID/GID, sudo 用 SUDO_USER) ----
fix_owner() {
    if [ -n "${HOST_UID:-}" ] && [ -n "${HOST_GID:-}" ]; then
        chown "$HOST_UID:$HOST_GID" "$@" 2>/dev/null || true
    elif [ -n "${SUDO_USER:-}" ]; then
        chown "$SUDO_USER:$SUDO_USER" "$@" 2>/dev/null || true
    fi
}

# ---- check tools ----
need=(curl xz parted e2fsck resize2fs dd losetup partprobe truncate openssl blockdev)
miss=()
for t in "${need[@]}"; do command -v "$t" >/dev/null 2>&1 || miss+=("$t"); done
if [ ${#miss[@]} -gt 0 ]; then
    echo "錯誤: 缺少工具: ${miss[*]}" >&2
    echo "  apt install -y curl xz-utils parted e2fsprogs util-linux openssl" >&2
    exit 1
fi

# ---- get RPi OS Lite ----
# 優先用環境變數 (docker wrapper 會設), 否則用呼叫者的 home
if [ -n "${RESCUE_CACHE_DIR:-}" ]; then
    CACHE_DIR="$RESCUE_CACHE_DIR"
elif [ -n "${SUDO_USER:-}" ]; then
    CACHE_DIR="/home/$SUDO_USER/.cache/rpi-rescue-build"
else
    CACHE_DIR="${HOME}/.cache/rpi-rescue-build"
fi
mkdir -p "$CACHE_DIR"

URL="https://downloads.raspberrypi.com/raspios_lite_arm64_latest"
SHA_URL="${URL}.sha256"
IMG_XZ="$CACHE_DIR/rpios-lite.img.xz"
IMG="$CACHE_DIR/rpios-lite.img"

echo ""
echo ">>> 取得 Raspberry Pi OS Lite 64-bit..."
if [ ! -f "$IMG_XZ" ]; then
    echo "    下載中 (約 500 MB)..."
    curl -fL --progress-bar -o "$IMG_XZ.tmp" "$URL"
    mv "$IMG_XZ.tmp" "$IMG_XZ"
else
    echo "    使用快取: $IMG_XZ"
fi

if curl -fsSL "$SHA_URL" -o "$CACHE_DIR/rpios.sha256" 2>/dev/null; then
    EXPECTED=$(awk '{print $1}' "$CACHE_DIR/rpios.sha256")
    ACTUAL=$(sha256sum "$IMG_XZ" | awk '{print $1}')
    if [ "$EXPECTED" != "$ACTUAL" ]; then
        echo "警告: SHA256 不符, 重新下載..."
        rm -f "$IMG_XZ" "$IMG"
        curl -fL --progress-bar -o "$IMG_XZ" "$URL"
    fi
fi

if [ ! -f "$IMG" ] || [ "$IMG_XZ" -nt "$IMG" ]; then
    echo "    解壓中..."
    xz -dkf "$IMG_XZ"
fi
fix_owner "$IMG_XZ" "$IMG" "$CACHE_DIR/rpios.sha256" 2>/dev/null || true

# ---- cleanup setup ----
LOOP_DEV=""
MNT_BOOT=""
MNT_ROOT=""
cleanup() {
    sync || true
    [ -n "$MNT_BOOT" ] && mountpoint -q "$MNT_BOOT" && umount "$MNT_BOOT" 2>/dev/null || true
    [ -n "$MNT_ROOT" ] && mountpoint -q "$MNT_ROOT" && umount "$MNT_ROOT" 2>/dev/null || true
    [ -n "$MNT_BOOT" ] && rmdir "$MNT_BOOT" 2>/dev/null || true
    [ -n "$MNT_ROOT" ] && rmdir "$MNT_ROOT" 2>/dev/null || true
    [ -n "$LOOP_DEV" ] && losetup -d "$LOOP_DEV" 2>/dev/null || true
}
trap cleanup EXIT

# ---- build sparse image ----
echo ""
echo ">>> 建立 ${SIZE} sparse image: $OUTPUT"
truncate -s "$SIZE" "$OUTPUT"

# 確認 size 有比 RPi OS .img 大
IMG_BYTES=$(stat -c%s "$IMG")
OUT_BYTES=$(stat -c%s "$OUTPUT")
if [ "$OUT_BYTES" -lt "$IMG_BYTES" ]; then
    echo "錯誤: --size $SIZE ($OUT_BYTES bytes) 小於 RPi OS 基底 image ($IMG_BYTES bytes)" >&2
    exit 1
fi

# ---- attach loop ----
echo ">>> 設定 loop device..."
LOOP_DEV=$(losetup -fP --show "$OUTPUT")
echo "    $OUTPUT → $LOOP_DEV"

# ---- dd RPi OS into loop ----
echo ""
echo ">>> 寫入 RPi OS Lite 到 loop device..."
dd if="$IMG" of="$LOOP_DEV" bs=4M conv=fsync,sparse status=progress
sync

# 重新掃描分割區 (dd 改了 partition table)
losetup -d "$LOOP_DEV"
sleep 1
LOOP_DEV=$(losetup -fP --show "$OUTPUT")
sleep 1

P1="${LOOP_DEV}p1"
P2="${LOOP_DEV}p2"
[ -b "$P1" ] || { echo "錯誤: $P1 不存在" >&2; exit 1; }
[ -b "$P2" ] || { echo "錯誤: $P2 不存在" >&2; exit 1; }

# ---- resize partition 2 to fill image ----
echo ""
echo ">>> 擴展 rootfs 分割區到 ${SIZE}..."
parted -s "$LOOP_DEV" resizepart 2 100%
partprobe "$LOOP_DEV"
sleep 1

# best-effort fs resize
RESIZED=0
if e2fsck -fy "$P2" >/dev/null 2>&1 || true; then
    if resize2fs "$P2" 2>/dev/null; then
        echo "    OK: rootfs 已擴到 ${SIZE}"
        RESIZED=1
    fi
fi
if [ "$RESIZED" = 0 ]; then
    echo "    !! 主機 e2fsprogs 太舊, 無法擴展 ext4 fs"
    echo "    !! 分割區已是 ${SIZE}, 但 fs 仍是原始大小 (~2.5G)"
    echo "    !! Pi 第一次開機時 firstboot 會自動 resize"
fi

# ---- mount & inject ----
MNT_BOOT=$(mktemp -d)
MNT_ROOT=$(mktemp -d)
mount "$P1" "$MNT_BOOT"
mount "$P2" "$MNT_ROOT"

echo ""
echo ">>> 注入 rescue 檔案..."

# enable SSH
touch "$MNT_BOOT/ssh"

# 預設帳號 rescue / rescue
PWHASH=$(openssl passwd -6 rescue)
echo "rescue:$PWHASH" > "$MNT_BOOT/userconf.txt"

# rescue 程式
mkdir -p "$MNT_ROOT/opt/rescue"
install -m 0755 "$RESCUE_SRC/rescue.sh"          "$MNT_ROOT/opt/rescue/rescue.sh"
install -m 0644 "$RESCUE_SRC/rpi-rescue.service" "$MNT_ROOT/etc/systemd/system/rpi-rescue.service"

mkdir -p "$MNT_ROOT/etc/systemd/system/multi-user.target.wants"
ln -sf /etc/systemd/system/rpi-rescue.service \
    "$MNT_ROOT/etc/systemd/system/multi-user.target.wants/rpi-rescue.service"
ln -sf /dev/null "$MNT_ROOT/etc/systemd/system/getty@tty1.service"

# ---- copy target image (optional) ----
if [ -n "$TARGET_IMG" ]; then
    echo ""
    echo ">>> 複製 target image..."
    AVAIL=$(df -B1 --output=avail "$MNT_ROOT" | tail -n1)
    if [[ "$TARGET_IMG" == *.xz ]]; then
        TGT_SZ=$(stat -c%s "$TARGET_IMG")
    else
        TGT_SZ=$(stat -c%s "$TARGET_IMG")  # 估壓縮後 ≤ 原始
    fi
    if [ "$TGT_SZ" -gt "$AVAIL" ]; then
        echo "錯誤: target image 需 ~${TGT_SZ} bytes, rootfs 只剩 ${AVAIL} bytes" >&2
        if [ "$RESIZED" = 0 ]; then
            echo "提示: 因為主機 e2fsprogs 太舊 resize 失敗, rootfs 沒擴大." >&2
            echo "      升級 e2fsprogs 後重做即可 (見最後說明)." >&2
        fi
        exit 1
    fi
    case "$TARGET_IMG" in
        *.xz)
            cp -v "$TARGET_IMG" "$MNT_ROOT/opt/rescue/target.img.xz"
            ;;
        *)
            echo "    壓縮中 (xz -T0)..."
            xz -T0 -c "$TARGET_IMG" > "$MNT_ROOT/opt/rescue/target.img.xz"
            ;;
    esac
    ls -lh "$MNT_ROOT/opt/rescue/"
fi

# ---- finalize ----
sync
umount "$MNT_BOOT"
umount "$MNT_ROOT"
rmdir "$MNT_BOOT" "$MNT_ROOT"
MNT_BOOT="" MNT_ROOT=""
losetup -d "$LOOP_DEV"
LOOP_DEV=""

fix_owner "$OUTPUT"

# ---- compress (optional) ----
if [ "$COMPRESS" = 1 ]; then
    echo ""
    echo ">>> 壓縮中 (xz -T0)..."
    xz -T0 -f "$OUTPUT"
    OUTPUT="${OUTPUT}.xz"
    fix_owner "$OUTPUT"
fi

trap - EXIT

# ---- summary ----
DISK_SZ=$(du -h "$OUTPUT" | awk '{print $1}')
APPARENT=$(du -h --apparent-size "$OUTPUT" | awk '{print $1}')

echo ""
echo "============================================="
echo " 完成!"
echo "============================================="
echo ""
echo " 輸出檔案:  $OUTPUT"
echo " 顯示大小:  $APPARENT  (sparse, 實際佔磁碟 $DISK_SZ)"
echo ""
echo " 燒錄到 USB 隨身碟 (容量 ≥ $APPARENT):"
echo ""
if [[ "$OUTPUT" == *.xz ]]; then
    echo "   xzcat \"$OUTPUT\" | sudo dd of=/dev/sdX bs=4M conv=fsync status=progress"
else
    echo "   sudo dd if=\"$OUTPUT\" of=/dev/sdX bs=4M conv=fsync status=progress"
fi
echo ""
echo "   或用 Raspberry Pi Imager → 'Use custom image' → 選此檔案"
echo ""
echo " 然後在 RPi4 上跑一次 set-boot-order.sh 設 EEPROM USB 優先"
echo ""
if [ "$RESIZED" = 0 ]; then
    echo " 注意: 此電腦的 e2fsprogs 太舊, 沒擴展 rootfs."
    echo " Pi 第一次從 USB 開機時會自動 resize, 不影響使用 — 但若還沒放"
    echo " target image, 你只能放 ~1G 以下的檔案到 /opt/rescue/."
    echo " 升級 e2fsprogs 即可解決:"
    echo "   git clone https://git.kernel.org/pub/scm/fs/ext2/e2fsprogs.git"
    echo "   cd e2fsprogs && ./configure && make -j && sudo make install"
    echo ""
fi
if [ -z "$TARGET_IMG" ]; then
    echo " 之後要補 target image 進去 (在這台電腦上):"
    echo "   sudo losetup -fP --show $OUTPUT     # 假設輸出 /dev/loopN"
    echo "   sudo mount /dev/loopNp2 /mnt"
    echo "   sudo cp your-image.img.xz /mnt/opt/rescue/target.img.xz"
    echo "   sudo umount /mnt && sudo losetup -d /dev/loopN"
fi
