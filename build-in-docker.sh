#!/bin/bash
# build-in-docker.sh — 在 Docker container 內跑 build-rescue-image.sh
#
# 容器: Ubuntu 24.04 + 新版 e2fsprogs (1.47+), 不會碰到 host 工具版本問題.
# Host 只需要安裝 docker, 其他工具不必動.
#
# 用法 (參數跟 build-rescue-image.sh 完全一樣):
#   ./build-in-docker.sh [OPTIONS] [target-image]
#
# 範例:
#   ./build-in-docker.sh
#   ./build-in-docker.sh -s 8G -o ~/rescue.img
#   ./build-in-docker.sh --compress ~/Downloads/myproject.img.xz
#
# 第一次執行會 docker build (~1-2 分鐘下載 ubuntu base + apt). 之後跑得很快.
# 不需要 sudo (除非你的 user 不在 docker group).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IMG_TAG="rpi-rescue-builder:latest"

command -v docker >/dev/null || {
    echo "錯誤: 找不到 docker." >&2
    echo "  Ubuntu/Debian: sudo apt install docker.io" >&2
    echo "  其他: https://docs.docker.com/engine/install/" >&2
    exit 1
}

[ -f "$SCRIPT_DIR/Dockerfile" ] || { echo "錯誤: $SCRIPT_DIR/Dockerfile 不存在" >&2; exit 1; }
[ -f "$SCRIPT_DIR/build-rescue-image.sh" ] || { echo "錯誤: build-rescue-image.sh 不存在" >&2; exit 1; }

# ---- build container image (cached 後幾乎瞬間) ----
echo ">>> 確認 docker image $IMG_TAG..."
docker build -t "$IMG_TAG" "$SCRIPT_DIR" >&2

# ---- 收集所有要 mount 的「最上層目錄」(host:container 同路徑) ----
# Dedup: 若 A 是 B 的 ancestor (含相等), 只 mount A.
# 避免 docker 對 nested bind mount 的奇怪行為.
declare -a CANDIDATES=()

CANDIDATES+=("$HOME")
CANDIDATES+=("$PWD")
CANDIDATES+=("$SCRIPT_DIR")

# host cache dir
CACHE_DIR="${HOME}/.cache/rpi-rescue-build"
mkdir -p "$CACHE_DIR"
CANDIDATES+=("$CACHE_DIR")

# 任何看起來是路徑的參數, 它的 parent dir 也加入
for arg in "$@"; do
    case "$arg" in
        */*)
            d=$(dirname "$(realpath -m "$arg" 2>/dev/null || true)")
            [ -d "$d" ] && CANDIDATES+=("$d")
            ;;
    esac
done

# 把所有 candidate 改成 absolute, dedup, 然後刪掉是其他人 subdir 的項目
declare -a ABS=()
for p in "${CANDIDATES[@]}"; do
    [ -e "$p" ] || continue
    p=$(realpath -m "$p" 2>/dev/null) || continue
    ABS+=("$p")
done

# 排序 (短的在前) 以便去除 subdirs
mapfile -t SORTED < <(printf '%s\n' "${ABS[@]}" | sort -u)

declare -a FINAL=()
for p in "${SORTED[@]}"; do
    is_subdir=0
    for q in "${FINAL[@]}"; do
        case "$p" in
            "$q"|"$q"/*) is_subdir=1; break ;;
        esac
    done
    [ "$is_subdir" = 0 ] && FINAL+=("$p")
done

declare -a MOUNT_ARGS=()
for p in "${FINAL[@]}"; do
    MOUNT_ARGS+=(-v "$p:$p")
done

# ---- ownership: 用 host 的 uid/gid (sudo 跑時優先用 SUDO_UID) ----
HOST_UID="${SUDO_UID:-$(id -u)}"
HOST_GID="${SUDO_GID:-$(id -g)}"

# ---- TTY flags: 只在 stdin/stdout 真的是 TTY 時加 -t ----
# 否則 (例如 pipe 給 tee) docker 會靜默失敗
TTY_FLAGS=()
if [ -t 0 ]; then TTY_FLAGS+=(-i); fi
if [ -t 1 ]; then TTY_FLAGS+=(-t); fi

# ---- run ----
echo ">>> mount: ${FINAL[*]}" >&2
echo ">>> 執行 build-rescue-image.sh..." >&2
docker run --rm "${TTY_FLAGS[@]}" \
    --privileged \
    "${MOUNT_ARGS[@]}" \
    -v /dev:/dev \
    -w "$PWD" \
    -e HOST_UID="$HOST_UID" \
    -e HOST_GID="$HOST_GID" \
    -e RESCUE_CACHE_DIR="$CACHE_DIR" \
    "$IMG_TAG" \
    bash "$SCRIPT_DIR/build-rescue-image.sh" "$@"
RC=$?

if [ "$RC" -ne 0 ]; then
    echo "" >&2
    echo "錯誤: docker run 結束碼 $RC" >&2
    exit "$RC"
fi
