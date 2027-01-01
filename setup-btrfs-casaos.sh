#!/bin/bash
#
# setup-btrfs-casaos.sh
# - Tạo pool Btrfs RAID mới hoặc mount lại pool cũ (KHÔNG format)
# - Xử lý tự động unmount, kill tiến trình giữ ổ, khóa udev
# - Mount vào /DATA/nas cho CasaOS
# - Tự cài CasaOS nếu chưa có
#
set -e

# ===== CẤU HÌNH =====
SUBVOL_NAME="@nas_share"
FS_LABEL="NAS_BTRFS_POOL"
MOUNT_POINT="/DATA/nas"
COMMON_OPTS="defaults,noatime,nofail,compress=zstd,subvol=${SUBVOL_NAME}"

# Màu sắc
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; CYAN='\033[0;36m'; NC='\033[0m'
log_info()  { echo -e "${GREEN}[INFO]${NC} $1"; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC} $1"; }
log_error() { echo -e "${RED}[ERROR]${NC} $1"; }
log_step()  { echo -e "\n${BLUE}===== $1 =====${NC}"; }

[[ $EUID -ne 0 ]] && { log_error "Chạy bằng sudo/root."; exit 1; }

# Đảm bảo udev queue luôn được bật lại nếu script lỗi giữa chừng
cleanup_udev() {
    udevadm control --start-exec-queue 2>/dev/null || true
}
trap cleanup_udev EXIT

# ============================================================
# HÀM TIỆN ÍCH
# ============================================================
safe_unmount() {
    local target="$1"
    findmnt -n "$target" >/dev/null 2>&1 || return 0
    log_warn "Unmount $target..."
    umount "$target" 2>/dev/null || umount -l "$target" 2>/dev/null || {
        fuser -km "$target" 2>/dev/null || true
        sleep 1
        umount "$target" 2>/dev/null || umount -l "$target" 2>/dev/null || true
    }
}

unmount_disk_all() {
    local disk="$1"
    # Tắt swap nếu phân vùng của disk đang làm swap
    for swp in $(swapon --show=NAME --noheadings 2>/dev/null || true); do
        case "$swp" in "$disk"*) swapoff "$swp" 2>/dev/null || true ;; esac
    done

    # Unmount từng phân vùng con
    while read -r part; do
        [[ -z "$part" ]] && continue
        fuser -km "/dev/$part" 2>/dev/null || true
        umount "/dev/$part" 2>/dev/null || umount -l "/dev/$part" 2>/dev/null || true
    done < <(lsblk -no NAME "$disk" 2>/dev/null | tail -n +2 || true)

    # Unmount cả disk (nếu mount trực tiếp)
    fuser -km "$disk" 2>/dev/null || true
    umount "$disk" 2>/dev/null || umount -l "$disk" 2>/dev/null || true
}

# ============================================================
# BƯỚC 1: CHỌN CHẾ ĐỘ
# ============================================================
log_step "BƯỚC 1: CHỌN CHẾ ĐỘ"
echo "1) TẠO POOL BTRFS MỚI   - Format ổ và tạo RAID (XÓA TOÀN BỘ DỮ LIỆU)"
echo "2) KẾT NỐI POOL CŨ      - Mount lại pool đã có (GIỮ NGUYÊN DỮ LIỆU)"
read -rp "Chọn chế độ (1/2): " MODE

case "$MODE" in
    1) POOL_MODE="create" ;;
    2) POOL_MODE="reconnect" ;;
    *) log_error "Lựa chọn không hợp lệ."; exit 1 ;;
esac

# ============================================================
# BƯỚC 2: QUÉT Ổ ĐĨA
# ============================================================
log_step "BƯỚC 2: QUÉT Ổ ĐĨA"
ROOT_SRC=$(findmnt -n -o SOURCE /)
ROOT_DISK=$(lsblk -no PKNAME "$ROOT_SRC" | head -1)
[[ -z "$ROOT_DISK" ]] && ROOT_DISK=$(basename "$ROOT_SRC")

echo "Các ổ đĩa khả dụng (đã loại trừ ổ hệ thống '$ROOT_DISK'):"
echo "--------------------------------------------------------"
printf "%-12s %-10s %-12s %-12s %s\n" "DEVICE" "SIZE" "FSTYPE" "MOUNTED" "MODEL"
while IFS= read -r line; do
    DEV=$(echo "$line" | awk '{print $1}')
    SIZE=$(echo "$line" | awk '{print $2}')
    FS=$(echo "$line" | awk '{print $3}')
    MODEL=$(echo "$line" | cut -d' ' -f4-)

    [[ "$DEV" == "/dev/$ROOT_DISK" ]] && continue
    [[ "$FS" == "" ]] && FS="(trống)"

    MP=$(findmnt -n -o TARGET "$DEV" 2>/dev/null | head -1 || true)
    MOUNTED="No"
    [[ -n "$MP" ]] && MOUNTED="Yes ($MP)"

    printf "%-12s %-10s %-12s %-12s %s\n" "$DEV" "$SIZE" "$FS" "$MOUNTED" "$MODEL"
done < <(lsblk -dpno NAME,SIZE,FSTYPE,MODEL | grep -v "loop")
echo "--------------------------------------------------------"

# ============================================================
# BƯỚC 3: XỬ LÝ THEO CHẾ ĐỘ
# ============================================================
FS_UUID=""
TARGET_DISK=""

if [[ "$POOL_MODE" == "reconnect" ]]; then
    log_step "BƯỚC 3: KẾT NỐI LẠI POOL CŨ (KHÔNG FORMAT)"
    btrfs device scan 2>/dev/null || true
    log_info "Các pool Btrfs hiện có:"
    btrfs filesystem show 2>/dev/null || true
    echo ""

    read -rp "Nhập thiết bị đại diện cho pool (vd /dev/sdb): " TARGET_DISK
    [[ ! -b "$TARGET_DISK" ]] && { log_error "Thiết bị '$TARGET_DISK' không tồn tại."; exit 1; }

    FS_TYPE=$(blkid -s TYPE -o value "$TARGET_DISK" 2>/dev/null || true)
    if [[ "$FS_TYPE" != "btrfs" ]]; then
        log_error "Thiết bị '$TARGET_DISK' không phải Btrfs (hiện tại: ${FS_TYPE:-trống})."
        exit 1
    fi

    FS_UUID=$(blkid -s UUID -o value "$TARGET_DISK" 2>/dev/null || true)
    [[ -z "$FS_UUID" ]] && { log_error "Không lấy được UUID."; exit 1; }
    log_info "UUID pool: $FS_UUID"

    # Unmount nếu pool đang mount ở đâu đó
    while read -r mp; do
        [[ -n "$mp" ]] && safe_unmount "$mp"
    done < <(lsblk -no MOUNTPOINT "$TARGET_DISK" 2>/dev/null | grep -v '^$' || true)
    OLD_MP=$(findmnt -n -o TARGET "UUID=$FS_UUID" 2>/dev/null | head -1 || true)
    [[ -n "$OLD_MP" ]] && safe_unmount "$OLD_MP"

    # Kiểm tra subvolume @nas_share
    TEMP_MNT=$(mktemp -d)
    if mount -o ro "UUID=$FS_UUID" "$TEMP_MNT" 2>/dev/null; then
        if btrfs subvolume list "$TEMP_MNT" 2>/dev/null | grep -q "$SUBVOL_NAME"; then
            log_info "Subvolume '$SUBVOL_NAME' tồn tại."
        else
            log_warn "Không thấy subvolume '$SUBVOL_NAME'! Các subvolume hiện có:"
            btrfs subvolume list "$TEMP_MNT" 2>/dev/null || true
            read -rp "Tiếp tục với top-level (không dùng subvol=)? (yes/no): " USE_TOP
            if [[ "$USE_TOP" == "yes" ]]; then
                COMMON_OPTS="defaults,noatime,nofail,compress=zstd"
            else
                umount "$TEMP_MNT"; rmdir "$TEMP_MNT"
                exit 1
            fi
        fi
        umount "$TEMP_MNT"
    fi
    rmdir "$TEMP_MNT"

else
    log_step "BƯỚC 3: TẠO POOL BTRFS MỚI (SẼ FORMAT Ổ)"
    read -rp "Nhập danh sách ổ đĩa cách nhau bởi dấu cách: " DISK_INPUT
    mapfile -t TARGET_DISKS < <(echo "$DISK_INPUT" | tr -s ' ' '\n' | sed '/^$/d')

    [ ${#TARGET_DISKS[@]} -eq 0 ] && { log_error "Chưa nhập ổ nào."; exit 1; }
    for disk in "${TARGET_DISKS[@]}"; do
        [[ ! -b "$disk" ]] && { log_error "Thiết bị '$disk' không hợp lệ."; exit 1; }
    done

    log_info "Đã chọn ${#TARGET_DISKS[@]} ổ:"
    for d in "${TARGET_DISKS[@]}"; do echo "   - $d"; done

    echo ""
    echo "1) RAID0  - Gộp dung lượng, KHÔNG dự phòng (mất 1 ổ = mất hết)"
    echo "2) RAID1  - Sao lưu dự phòng, dung lượng chia đôi"
    echo "3) Single - Mỗi ổ độc lập"
    read -rp "Chọn RAID (1/2/3): " RAID_CHOICE
    case $RAID_CHOICE in
        1) RAID_DATA="raid0"; RAID_META="raid1" ;;
        2) RAID_DATA="raid1"; RAID_META="raid1" ;;
        3) RAID_DATA="single"; RAID_META="single" ;;
        *) log_error "Lựa chọn không hợp lệ."; exit 1 ;;
    esac

    log_warn "⚠️  TOÀN BỘ DỮ LIỆU TRÊN CÁC Ổ SAU SẼ BỊ XÓA VĨNH VIỄN:"
    for d in "${TARGET_DISKS[@]}"; do
        FS_NOW=$(lsblk -no FSTYPE "$d" 2>/dev/null | head -1 || true)
        SIZE_NOW=$(lsblk -dno SIZE "$d" 2>/dev/null || true)
        echo -e "   - ${CYAN}$d${NC} ($SIZE_NOW) - FS: ${FS_NOW:-trống}"
    done
    read -rp "Gõ 'DELETE-ALL' để xác nhận: " CONFIRM
    [[ "$CONFIRM" != "DELETE-ALL" ]] && { log_info "Đã hủy."; exit 0; }

    # Dừng dịch vụ có thể giữ ổ
    log_info "Tạm dừng các dịch vụ có thể giữ ổ..."
    for svc in casaos.service docker.socket docker.service containerd.service udisks2.service smbd.service nmbd.service; do
        systemctl is-active --quiet "$svc" 2>/dev/null && systemctl stop "$svc" 2>/dev/null || true
    done

    # Unmount + kill mọi tiến trình giữ ổ
    log_info "Unmount và giải phóng các ổ..."
    for disk in "${TARGET_DISKS[@]}"; do
        unmount_disk_all "$disk"
    done
    sleep 2

    # Khóa udev queue để tránh race "Device or resource busy"
    log_info "Tạm dừng udev event queue để tránh tranh chấp..."
    udevadm control --stop-exec-queue 2>/dev/null || true
    udevadm settle --timeout=10 2>/dev/null || true

    # Xóa signature cũ
    log_info "Xóa metadata/signature cũ..."
    for disk in "${TARGET_DISKS[@]}"; do
        wipefs -a -f "$disk" 2>/dev/null || true
    done

    # Tạo pool Btrfs
    log_info "Đang tạo Btrfs pool (Data=$RAID_DATA, Meta=$RAID_META)..."
    mkfs.btrfs -f -L "$FS_LABEL" -d "$RAID_DATA" -m "$RAID_META" "${TARGET_DISKS[@]}"

    # Tạo subvolume @nas_share
    log_info "Tạo subvolume $SUBVOL_NAME..."
    TEMP_MNT=$(mktemp -d)
    mount "${TARGET_DISKS[0]}" "$TEMP_MNT"
    btrfs subvolume create "$TEMP_MNT/$SUBVOL_NAME"
    umount "$TEMP_MNT"
    rmdir "$TEMP_MNT"

    FS_UUID=$(blkid -s UUID -o value "${TARGET_DISKS[0]}")
    TARGET_DISK="${TARGET_DISKS[0]}"
    log_info "UUID pool: $FS_UUID"
fi

# ============================================================
# BƯỚC 4: MOUNT VÀO CASAOS (/DATA/nas)
# ============================================================
log_step "BƯỚC 4: MOUNT VÀO $MOUNT_POINT"

# Unmount nếu mount point đang bận
safe_unmount "$MOUNT_POINT"
mkdir -p "$MOUNT_POINT"

# Backup fstab
cp /etc/fstab "/etc/fstab.bak.$(date +%s)"

# Xóa dòng cũ trùng UUID hoặc trùng mount point
sed -i "\|^UUID=${FS_UUID} |d" /etc/fstab
sed -i "\|[[:space:]]${MOUNT_POINT}[[:space:]]|d" /etc/fstab

FSTAB_LINE="UUID=${FS_UUID} ${MOUNT_POINT} btrfs ${COMMON_OPTS} 0 0"
echo "$FSTAB_LINE" >> /etc/fstab
log_info "Đã ghi fstab: $FSTAB_LINE"

systemctl daemon-reload

log_info "Đang mount..."
if mount -a 2>&1; then
    log_info "Mount thành công."
else
    log_error "Mount thất bại. Kiểm tra /etc/fstab hoặc thiếu ổ trong pool."
    exit 1
fi

df -hT "$MOUNT_POINT"

# ============================================================
# BƯỚC 5: KIỂM TRA SỨC KHỎE POOL
# ============================================================
log_step "BƯỚC 5: KIỂM TRA POOL"
btrfs filesystem show "$MOUNT_POINT" 2>/dev/null || true
log_info "Kiểm tra lỗi I/O (tất cả phải = 0):"
btrfs device stats "$MOUNT_POINT" 2>/dev/null || true

# ============================================================
# BƯỚC 6: CÀI CASAOS NẾU CHƯA CÓ + TÍCH HỢP
# ============================================================
log_step "BƯỚC 6: CASAOS"

if ! systemctl list-unit-files 2>/dev/null | grep -q "^casaos.service"; then
    log_warn "CasaOS chưa được cài đặt. Bắt đầu cài đặt..."
    if ! command -v curl >/dev/null 2>&1; then
        apt-get update && apt-get install -y curl
    fi
    curl -fsSL https://get.casaos.io | bash
    log_info "Đã cài đặt CasaOS."
else
    log_info "CasaOS đã được cài đặt."
fi

# Cấp quyền cho CasaOS
chown -R root:root "$MOUNT_POINT"
chmod 755 "$MOUNT_POINT"

# Sửa lỗi fs_type viết hoa trong DB CasaOS (nếu có)
CASAOS_DB="/var/lib/casaos/db/local-storage.db"
if [ -f "$CASAOS_DB" ] && command -v sqlite3 >/dev/null 2>&1; then
    sqlite3 "$CASAOS_DB" "UPDATE raids SET fs_type='btrfs' WHERE fs_type='BTRFS';" 2>/dev/null || true
fi

# Bật lại các dịch vụ đã dừng
for svc in udisks2.service smbd.service nmbd.service docker.socket docker.service containerd.service casaos.service; do
    systemctl is-enabled --quiet "$svc" 2>/dev/null && systemctl start "$svc" 2>/dev/null || true
done
systemctl restart casaos.service 2>/dev/null || true

# ============================================================
# TỔNG KẾT
# ============================================================
log_step "HOÀN TẤT"
BOX_IP=$(hostname -I | awk '{print $1}')
POOL_SIZE=$(df -h --output=size "$MOUNT_POINT" | tail -1 | tr -d ' ')

echo ""
echo "  • Chế độ      : $POOL_MODE"
echo "  • Mount point : $MOUNT_POINT"
echo "  • Dung lượng  : $POOL_SIZE"
echo "  • UUID        : $FS_UUID"
echo ""
log_info "CasaOS: http://${BOX_IP}"
log_info "Trong CasaOS vào Storage → Add Storage → Host Path → $MOUNT_POINT"
echo ""
log_warn "RAID0 không có dự phòng: luôn umount + poweroff trước khi rút ổ."