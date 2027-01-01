#!/usr/bin/env bash
# GleamOS (chỉ có bản amd64) chạy trong Docker qua QEMU.
# Trên ARM64 (FPT T550) là giả lập toàn bộ CPU x86: rất chậm, chỉ để thử nghiệm.
set -euo pipefail

BASE="${BASE:-/DATA/nas/VM/GLEAM-OS}"
EXPORT_DIR="${EXPORT_DIR:-${BASE}-export}"
REPO=https://github.com/Spidermonkey1234/gleam-os
IMAGE=qemux/qemu
PORT="${PORT:-8006}"
NAME=gleamos

die() { echo "LỖI: $*" >&2; exit 1; }
dc() { docker compose -f "$BASE/docker-compose.yml" "$@"; }

preflight() {
  [ "$(id -u)" = 0 ] || die "hãy chạy bằng sudo"
  for c in docker curl git sha256sum; do command -v "$c" >/dev/null || die "thiếu lệnh: $c"; done
  docker compose version >/dev/null 2>&1 || die "thiếu docker compose (apt install docker-compose-plugin)"
}

download_iso() {
  [ -f "$BASE/iso/gleam.iso" ] && return 0
  local tag ver file url
  tag=$(curl -fsSI "$REPO/releases/latest" | tr -d '\r' | awk -F/ 'tolower($0) ~ /^location:/ {print $NF}')
  [ -n "$tag" ] || die "không lấy được phiên bản mới nhất"
  ver=${tag#v}
  file="gleam-os-$ver-amd64.iso"
  url="$REPO/releases/download/$tag/$file"
  echo "Tải $file (khoảng 2 GB)..."
  curl -fL --retry 5 -C - -o "$BASE/iso/$file" "$url"
  local want got
  want=$(curl -fsSL "$url.sha256" | awk '{print $1; exit}')
  got=$(sha256sum "$BASE/iso/$file" | awk '{print $1}')
  [ "$want" = "$got" ] || die "sai SHA-256, hãy xóa $BASE/iso/$file rồi chạy lại"
  mv "$BASE/iso/$file" "$BASE/iso/gleam.iso"
  echo "$tag $got" > "$BASE/iso/VERSION"
}

write_compose() {
  local kvm=N ram=1G cores devices="" mem_mb
  cores=$(nproc)
  mem_mb=$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo)
  if [ "$(uname -m)" = x86_64 ] && [ -e /dev/kvm ]; then
    kvm=Y
    devices+=$'      - /dev/kvm\n'
    [ "$mem_mb" -gt 6000 ] && ram=4G
  else
    echo "CẢNH BÁO: không có KVM cho x86, sẽ giả lập bằng phần mềm (rất chậm)."
  fi
  [ -e /dev/net/tun ] && devices+=$'      - /dev/net/tun\n'

  {
    cat <<YML
services:
  $NAME:
    image: $IMAGE
    container_name: $NAME
    environment:
      KVM: "$kvm"
      RAM_SIZE: "${RAM_SIZE:-$ram}"
      CPU_CORES: "${CPU_CORES:-$cores}"
      DISK_SIZE: "${DISK_SIZE:-24G}"
      BOOT_MODE: "legacy"
    cap_add:
      - NET_ADMIN
    ports:
      - "$PORT:8006"
    volumes:
      - "$BASE/storage:/storage"
      - "$BASE/iso/gleam.iso:/boot.iso:ro"
    restart: unless-stopped
    stop_grace_period: 2m
YML
    [ -n "$devices" ] && printf '    devices:\n%s' "$devices"
  } > "$BASE/docker-compose.yml"
}

up() {
  mkdir -p "$BASE/iso" "$BASE/storage"
  local free_gb
  free_gb=$(df -Pk "$BASE" | awk 'NR==2 {print int($4/1048576)}')
  [ -f "$BASE/storage/data.img" ] || [ "$free_gb" -ge 20 ] || die "$BASE chỉ còn ${free_gb} GB, cần ít nhất 20 GB"
  download_iso
  [ -d "$BASE/source/.git" ] || git clone "$REPO.git" "$BASE/source"
  write_compose
  dc up -d
  echo "Mở http://$(hostname -I | awk '{print $1}'):$PORT trong trình duyệt."
}

export_all() {
  [ -f "$BASE/docker-compose.yml" ] || die "chưa cài, chạy: $0 up"
  local out
  out="$EXPORT_DIR/gleamos-$(date +%Y%m%d-%H%M%S)"
  mkdir -p "$out"
  # Dừng máy ảo để ổ đĩa được sao chép nhất quán, rồi bật lại nếu trước đó đang chạy
  if [ -n "$(docker ps -q -f "name=^${NAME}$")" ]; then
    trap 'dc start' EXIT
    dc stop
  fi
  docker save "$IMAGE" | gzip > "$out/qemu-image.tar.gz"
  tar --sparse -czf "$out/project.tar.gz" -C "$BASE" .
  cp "$0" "$out/gleamos.sh"
  (cd "$out" && sha256sum qemu-image.tar.gz project.tar.gz gleamos.sh > SHA256SUMS)
  echo "Đã export vào: $out"
}

import_all() {
  local src="${1:?cách dùng: $0 import <thư mục export>}"
  (cd "$src" && sha256sum -c SHA256SUMS) || die "file export bị hỏng"
  [ ! -e "$BASE/storage/data.img" ] || die "$BASE đã có ổ đĩa, không ghi đè"
  mkdir -p "$BASE"
  gunzip -c "$src/qemu-image.tar.gz" | docker load
  tar -xzf "$src/project.tar.gz" -C "$BASE"
  up
}

preflight
case "${1:-up}" in
  up) up ;;
  export) export_all ;;
  import) import_all "${2:-}" ;;
  stop) dc stop ;;
  logs) dc logs -f ;;
  *) die "lệnh: up | export | import <thư mục> | stop | logs" ;;
esac
