#!/bin/bash
#
# setup-btrfs-casaos-samba.sh
# - Tạo pool Btrfs mới HOẶC kết nối pool đã có (KHÔNG format)
# - Luôn chuẩn hóa /etc/fstab (nofail, compress=zstd, subvol=@nas_share)
# - Mount vào /DATA/nas cho CasaOS
# - Cài CasaOS nếu chưa có
# - Cấu hình Samba cho Windows 10/11 24H2:
#     + bật SMB2 + server signing = mandatory
#     + tắt guest/public
#     + user Samba: NgLoi (xóa nasuser cũ)
#
set -e

# ===== CẤU HÌNH =====
SUBVOL_NAME="@nas_share"
FS_LABEL="NAS_BTRFS_POOL"
MOUNT_POINT="/DATA/nas"
COMMON_BASE="defaults,noatime,nofail,compress=zstd"

SAMBA_USER="NgLoi"
OLD_SAMBA_USER="nasuser"
SAMBA_SHARE_NAME="NAS_Share"
CASAOS_SMB_CONF="/etc/samba/smb.casa.conf"
SMB_CONF="/etc/samba/smb.conf"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; CYAN='\033[0;36m'; NC='\033[0m'
log_info()  { echo -e "${GREEN}[INFO]${NC} $1"; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC} $1"; }
log_error() { echo -e "${RED}[ERROR]${NC} $1"; }
log_step()  { echo -e "\n${BLUE}===== $1 =====${NC}"; }

[[ $EUID -ne 0 ]] && { log_error "Chạy bằng sudo/root."; exit 1; }

cleanup_udev() { udevadm control --start-exec-queue 2>/dev/null || true; }
trap cleanup_udev EXIT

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
    for swp in $(swapon --show=NAME --noheadings 2>/dev/null || true); do
        case "$swp" in "$disk"*) swapoff "$swp" 2>/dev/null || true ;; esac
    done
    while read -r part; do
        [[ -z "$part" ]] && continue
        fuser -km "/dev/$part" 2>/dev/null || true
        umount "/dev/$part" 2>/dev/null || umount -l "/dev/$part" 2>/dev/null || true
    done < <(lsblk -no NAME "$disk" 2>/dev/null | tail -n +2 || true)
    fuser -km "$disk" 2>/dev/null || true
    umount "$disk" 2>/dev/null || umount -l "$disk" 2>/dev/null || true
}

# ============================================================
# BƯỚC 1: CHỌN CHẾ ĐỘ POOL
# ============================================================
log_step "BƯỚC 1: CHỌN CHẾ ĐỘ POOL"
echo "1) TẠO POOL BTRFS MỚI   - Format ổ (XÓA TOÀN BỘ DỮ LIỆU)"
echo "2) KẾT NỐI POOL CŨ      - Mount lại pool đã có (GIỮ NGUYÊN DỮ LIỆU)"
read -rp "Chọn chế độ (1/2): " MODE
case "$MODE" in
    1) POOL_MODE="create" ;;
    2) POOL_MODE="reconnect" ;;
    *) log_error "Lựa chọn không hợp lệ."; exit 1 ;;
esac

# ============================================================
# BƯỚC 2: CHỌN TÍCH HỢP
# ============================================================
log_step "BƯỚC 2: CHỌN TÍCH HỢP"
echo "1) CasaOS"
echo "2) Samba (Windows)"
echo "3) Cả CasaOS + Samba"
read -rp "Chọn (1/2/3): " PURPOSE
case "$PURPOSE" in
    1) DO_CASAOS=1; DO_SAMBA=0 ;;
    2) DO_CASAOS=0; DO_SAMBA=1 ;;
    3) DO_CASAOS=1; DO_SAMBA=1 ;;
    *) log_error "Lựa chọn không hợp lệ."; exit 1 ;;
esac

# ============================================================
# BƯỚC 3: XỬ LÝ POOL BTRFS
# ============================================================
FS_UUID=""
CURRENT_SUBVOL="$SUBVOL_NAME"

if [[ "$POOL_MODE" == "reconnect" ]]; then
    log_step "BƯỚC 3: KẾT NỐI POOL BTRFS CŨ (KHÔNG FORMAT)"
    btrfs device scan 2>/dev/null || true
    btrfs filesystem show 2>/dev/null || true
    echo ""

    mapfile -t POOL_UUIDS < <(blkid -t TYPE=btrfs -o value -s UUID 2>/dev/null | sort -u)
    [ ${#POOL_UUIDS[@]} -eq 0 ] && { log_error "Không tìm thấy pool Btrfs. Cắm đủ ổ rồi thử lại."; exit 1; }

    if [ ${#POOL_UUIDS[@]} -eq 1 ]; then
        FS_UUID="${POOL_UUIDS[0]}"
    else
        for i in "${!POOL_UUIDS[@]}"; do
            echo "  $((i+1))) ${POOL_UUIDS[$i]}"
        done
        read -rp "Chọn số thứ tự hoặc nhập UUID: " UINPUT
        if [[ "$UINPUT" =~ ^[0-9]+$ ]] && [ "$UINPUT" -ge 1 ] && [ "$UINPUT" -le "${#POOL_UUIDS[@]}" ]; then
            FS_UUID="${POOL_UUIDS[$((UINPUT-1))]}"
        else
            FS_UUID="$UINPUT"
        fi
    fi
    log_info "UUID pool: $FS_UUID"

    TMP=$(mktemp -d)
    if mount -o ro "UUID=$FS_UUID" "$TMP" 2>/dev/null; then
        if btrfs subvolume list "$TMP" 2>/dev/null | awk '{print $NF}' | grep -qx "$SUBVOL_NAME"; then
            log_info "Subvolume '$SUBVOL_NAME' tồn tại."
        else
            log_warn "Không thấy subvolume '$SUBVOL_NAME'. Dùng top-level."
            CURRENT_SUBVOL=""
        fi
        umount "$TMP"
    else
        log_warn "Không mount ro được để kiểm tra subvolume (có thể thiếu ổ)."
    fi
    rmdir "$TMP" 2>/dev/null || true

else
    log_step "BƯỚC 3: TẠO POOL BTRFS MỚI (XÓA DỮ LIỆU)"
    ROOT_SRC=$(findmnt -n -o SOURCE /)
    ROOT_DISK=$(lsblk -no PKNAME "$ROOT_SRC" | head -1)
    [[ -z "$ROOT_DISK" ]] && ROOT_DISK=$(basename "$ROOT_SRC")

    echo "Ổ khả dụng (đã loại trừ ổ hệ thống '$ROOT_DISK'):"
    printf "%-12s %-10s %-12s %s\n" "DEVICE" "SIZE" "FSTYPE" "MODEL"
    while IFS= read -r line; do
        DEV=$(echo "$line" | awk '{print $1}')
        SIZE=$(echo "$line" | awk '{print $2}')
        FS=$(echo "$line" | awk '{print $3}')
        MODEL=$(echo "$line" | cut -d' ' -f4-)
        [[ "$DEV" == "/dev/$ROOT_DISK" ]] && continue
        [[ -z "$FS" ]] && FS="(trống)"
        printf "%-12s %-10s %-12s %s\n" "$DEV" "$SIZE" "$FS" "$MODEL"
    done < <(lsblk -dpno NAME,SIZE,FSTYPE,MODEL | grep -v "loop")
    echo "--------------------------------------------------------"

    read -rp "Nhập danh sách ổ (vd: /dev/sda /dev/sdb /dev/sdc /dev/sdd): " DISK_INPUT
    mapfile -t TARGET_DISKS < <(echo "$DISK_INPUT" | tr -s ' ' '\n' | sed '/^$/d')
    [ ${#TARGET_DISKS[@]} -eq 0 ] && { log_error "Chưa nhập ổ."; exit 1; }
    for d in "${TARGET_DISKS[@]}"; do
        [[ ! -b "$d" ]] && { log_error "'$d' không hợp lệ."; exit 1; }
    done

    echo ""
    echo "1) RAID0  - Gộp dung lượng, KHÔNG dự phòng"
    echo "2) RAID1  - Sao lưu dự phòng"
    echo "3) Single"
    read -rp "Chọn RAID (1/2/3): " RAID_CHOICE
    case $RAID_CHOICE in
        1) RAID_DATA="raid0"; RAID_META="raid1" ;;
        2) RAID_DATA="raid1"; RAID_META="raid1" ;;
        3) RAID_DATA="single"; RAID_META="single" ;;
        *) log_error "Không hợp lệ."; exit 1 ;;
    esac

    log_warn "⚠️  TOÀN BỘ DỮ LIỆU TRÊN CÁC Ổ SAU SẼ BỊ XÓA:"
    printf '   - %s\n' "${TARGET_DISKS[@]}"
    read -rp "Gõ chính xác 'DELETE-ALL' để tiếp tục: " CONFIRM
    [[ "$CONFIRM" != "DELETE-ALL" ]] && { log_info "Đã hủy."; exit 0; }

    for svc in casaos.service docker.socket docker.service containerd.service udisks2.service smbd.service; do
        systemctl stop "$svc" 2>/dev/null || true
    done

    for d in "${TARGET_DISKS[@]}"; do unmount_disk_all "$d"; done
    sleep 2

    udevadm control --stop-exec-queue 2>/dev/null || true
    udevadm settle --timeout=10 2>/dev/null || true

    for d in "${TARGET_DISKS[@]}"; do wipefs -a -f "$d" 2>/dev/null || true; done

    log_info "Đang tạo Btrfs pool (Data=$RAID_DATA, Meta=$RAID_META)..."
    mkfs.btrfs -f -L "$FS_LABEL" -d "$RAID_DATA" -m "$RAID_META" "${TARGET_DISKS[@]}"

    TMP=$(mktemp -d)
    mount "${TARGET_DISKS[0]}" "$TMP"
    btrfs subvolume create "$TMP/$SUBVOL_NAME"
    umount "$TMP"; rmdir "$TMP"

    udevadm control --start-exec-queue 2>/dev/null || true

    FS_UUID=$(blkid -s UUID -o value "${TARGET_DISKS[0]}")
    log_info "UUID pool mới: $FS_UUID"
fi

# ============================================================
# BƯỚC 4: CẤU HÌNH /etc/fstab VÀ MOUNT VÀO /DATA/nas
# ============================================================
log_step "BƯỚC 4: CẤU HÌNH /etc/fstab VÀ MOUNT $MOUNT_POINT"

if [[ -n "$CURRENT_SUBVOL" ]]; then
    COMMON_OPTS="${COMMON_BASE},subvol=${CURRENT_SUBVOL}"
else
    COMMON_OPTS="${COMMON_BASE}"
fi

mkdir -p "$MOUNT_POINT"

# 1. Backup fstab
cp /etc/fstab "/etc/fstab.bak.$(date +%s)"

# 2. Xóa mọi dòng cũ liên quan /DATA/nas hoặc UUID pool (kể cả dòng lỗi bị cắt cụt)
sed -i "\|[[:space:]]${MOUNT_POINT}[[:space:]]|d" /etc/fstab
sed -i "\|${FS_UUID}|d" /etc/fstab

# 3. Ghi dòng chuẩn duy nhất
FSTAB_LINE="UUID=${FS_UUID} ${MOUNT_POINT} btrfs ${COMMON_OPTS} 0 0"
echo "$FSTAB_LINE" >> /etc/fstab
log_info "Đã ghi /etc/fstab: $FSTAB_LINE"

# 4. Nạp lại systemd và kiểm tra cú pháp fstab
systemctl daemon-reload
findmnt --verify >/dev/null 2>&1 || log_warn "findmnt --verify có cảnh báo (kiểm tra lại /etc/fstab)."

# 5. Nếu đang mount sai thiết bị thì unmount trước
CUR_UUID=$(findmnt -n -o UUID "$MOUNT_POINT" 2>/dev/null || true)
if [[ -n "$CUR_UUID" && "$CUR_UUID" != "$FS_UUID" ]]; then
    log_warn "$MOUNT_POINT đang mount thiết bị khác ($CUR_UUID). Unmount..."
    safe_unmount "$MOUNT_POINT"
fi

# 6. Mount lại theo fstab mới
if ! findmnt -n "$MOUNT_POINT" >/dev/null 2>&1; then
    mount "$MOUNT_POINT" 2>/dev/null || mount -a || { log_error "Mount thất bại. Kiểm tra /etc/fstab."; exit 1; }
else
    log_info "$MOUNT_POINT đã mount đúng pool. Giữ nguyên."
fi

df -hT "$MOUNT_POINT"
log_info "Kiểm tra lỗi I/O:"
btrfs device stats "$MOUNT_POINT" 2>/dev/null || true

# ============================================================
# BƯỚC 5: CASAOS
# ============================================================
if [[ "$DO_CASAOS" == "1" ]]; then
    log_step "BƯỚC 5: CASAOS"
    if ! systemctl list-unit-files 2>/dev/null | grep -q "^casaos.service"; then
        log_warn "CasaOS chưa cài. Đang cài..."
        if ! command -v curl >/dev/null 2>&1; then
            apt-get update && apt-get install -y curl
        fi
        curl -fsSL https://get.casaos.io | bash
    else
        log_info "CasaOS đã có."
    fi

    chown -R root:root "$MOUNT_POINT"
    chmod 755 "$MOUNT_POINT"

    CASAOS_DB="/var/lib/casaos/db/local-storage.db"
    if [ -f "$CASAOS_DB" ] && command -v sqlite3 >/dev/null 2>&1; then
        sqlite3 "$CASAOS_DB" "UPDATE raids SET fs_type='btrfs' WHERE fs_type='BTRFS';" 2>/dev/null || true
    fi

    systemctl restart casaos 2>/dev/null || true
    log_info "CasaOS sẵn sàng với $MOUNT_POINT."
fi

# ============================================================
# BƯỚC 6: SAMBA (Windows 10/11 24H2 + user NgLoi)
# ============================================================
if [[ "$DO_SAMBA" == "1" ]]; then
    log_step "BƯỚC 6: SAMBA (user $SAMBA_USER)"

    if ! dpkg -l 2>/dev/null | grep -q "^ii  samba "; then
        log_info "Cài Samba..."
        apt-get update && apt-get install -y samba
    fi

    # Xóa user cũ nasuser khỏi Samba + hệ thống
    if id "$OLD_SAMBA_USER" &>/dev/null || pdbedit -L 2>/dev/null | grep -q "^${OLD_SAMBA_USER}:"; then
        log_info "Xóa user cũ '$OLD_SAMBA_USER'..."
        smbpasswd -x "$OLD_SAMBA_USER" 2>/dev/null || true
        pdbedit -x -u "$OLD_SAMBA_USER" 2>/dev/null || true
        userdel "$OLD_SAMBA_USER" 2>/dev/null || true
    fi

    # Tạo user hệ thống + Samba cho NgLoi
    if ! id "$SAMBA_USER" &>/dev/null; then
        log_info "Tạo user hệ thống '$SAMBA_USER'..."
        useradd -M -s /usr/sbin/nologin "$SAMBA_USER"
    fi

    if ! pdbedit -L 2>/dev/null | grep -q "^${SAMBA_USER}:"; then
        log_warn "Đặt mật khẩu Samba cho '$SAMBA_USER' (dùng để đăng nhập từ Windows):"
        read -rsp "Nhập mật khẩu Samba: " SMB_PASS; echo
        (echo "$SMB_PASS"; echo "$SMB_PASS") | smbpasswd -a -s "$SAMBA_USER"
    else
        log_info "User Samba '$SAMBA_USER' đã có mật khẩu."
    fi

    # Quyền thư mục: force user = root nên giữ root:root để CasaOS không lỗi
    chown -R root:root "$MOUNT_POINT"
    chmod 755 "$MOUNT_POINT"

    # Backup cấu hình
    cp "$SMB_CONF" "${SMB_CONF}.bak.$(date +%s)" 2>/dev/null || true
    cp "$CASAOS_SMB_CONF" "${CASAOS_SMB_CONF}.bak.$(date +%s)" 2>/dev/null || true

    # Chuẩn hóa [global] trong smb.conf
    sed -i '/server signing = mandatory/d; /server min protocol = SMB2/d; /map to guest = Never/d; /security = user/d; /include = \/etc\/samba\/smb.casa.conf/d' "$SMB_CONF"
    if grep -q "^\[global\]" "$SMB_CONF"; then
        sed -i '/^\[global\]/a\   security = user\n   map to guest = Never\n   server min protocol = SMB2\n   server signing = mandatory\n   include = /etc/samba/smb.casa.conf' "$SMB_CONF"
    else
        cat >> "$SMB_CONF" <<EOF

[global]
   security = user
   map to guest = Never
   server min protocol = SMB2
   server signing = mandatory
   include = /etc/samba/smb.casa.conf
EOF
    fi

    # Đảm bảo smb.casa.conf tồn tại và có share mặc định nếu CasaOS chưa tạo
    touch "$CASAOS_SMB_CONF"
    if ! grep -q "^\[$SAMBA_SHARE_NAME\]" "$CASAOS_SMB_CONF"; then
        log_info "Tạo share mặc định [$SAMBA_SHARE_NAME] trong smb.casa.conf..."
        cat >> "$CASAOS_SMB_CONF" <<EOF

[$SAMBA_SHARE_NAME]
   comment = Btrfs NAS Share
   path = $MOUNT_POINT
   browseable = yes
   read only = no
   guest ok = no
   public = no
   valid users = $SAMBA_USER
   force user = root
   writable = yes
   create mask = 0664
   directory mask = 0775
   vfs objects = btrfs
EOF
    fi

    # Thay nasuser -> NgLoi và chuẩn hóa từng share trong smb.casa.conf
    sed -i "s/\b${OLD_SAMBA_USER}\b/${SAMBA_USER}/g" "$CASAOS_SMB_CONF" 2>/dev/null || true

    # Tắt guest/public cho mọi share
    awk '
    BEGIN{share=""}
    /^\[/ {share=$0}
    {
      if (share != "[global]" && share != "") {
        if ($0 ~ /^[[:space:]]*guest ok[[:space:]]*=/) { print "   guest ok = no"; next }
        if ($0 ~ /^[[:space:]]*public[[:space:]]*=/)   { print "   public = no"; next }
      }
      print
    }
    ' "$CASAOS_SMB_CONF" > "${CASAOS_SMB_CONF}.tmp"
    mv "${CASAOS_SMB_CONF}.tmp" "$CASAOS_SMB_CONF"

    # Thêm valid users = NgLoi và force user = root nếu thiếu trong từng share
    awk -v u="$SAMBA_USER" '
    /^\[/ {
        if (share != "" && share != "[global]") {
            if (!hasValid) print "   valid users = " u;
            if (!hasForce) print "   force user = root";
        }
        share=$0; hasValid=0; hasForce=0; print; next
    }
    /^[[:space:]]*valid users/ { hasValid=1 }
    /^[[:space:]]*force user/  { hasForce=1 }
    { print }
    END {
        if (share != "" && share != "[global]") {
            if (!hasValid) print "   valid users = " u;
            if (!hasForce) print "   force user = root";
        }
    }
    ' "$CASAOS_SMB_CONF" > "${CASAOS_SMB_CONF}.tmp"
    mv "${CASAOS_SMB_CONF}.tmp" "$CASAOS_SMB_CONF"

    testparm -s >/dev/null 2>&1 && log_info "Cấu hình Samba hợp lệ." || log_warn "testparm báo lỗi, kiểm tra cấu hình!"
    systemctl restart smbd
    systemctl enable smbd >/dev/null 2>&1
fi

# ============================================================
# TỔNG KẾT
# ============================================================
log_step "HOÀN TẤT"
IP=$(hostname -I | awk '{print $1}')
SIZE=$(df -h --output=size "$MOUNT_POINT" | tail -1 | tr -d ' ')

echo "  • Chế độ     : $POOL_MODE"
echo "  • Mount      : $MOUNT_POINT ($SIZE)"
echo "  • UUID       : $FS_UUID"
echo "  • Subvolume  : ${CURRENT_SUBVOL:-<top-level>}"
echo ""
[[ "$DO_CASAOS" == "1" ]] && echo "  CasaOS: http://${IP}  (Storage → Add Storage → Host Path → ${MOUNT_POINT} nếu cần)"
if [[ "$DO_SAMBA" == "1" ]]; then
    echo ""
    echo "  Samba (Windows 10/11 24H2):"
    echo "   1) Trên Windows (CMD Admin) xóa kết nối cũ:"
    echo "        net use * /delete /y"
    echo "   2) Truy cập: \\\\${IP}\\${SAMBA_SHARE_NAME}"
    echo "      User: ${SAMBA_USER}"
    echo "      Pass: mật khẩu bạn vừa nhập cho ${SAMBA_USER}"
    echo "   3) Hoặc mount ổ mạng:"
    echo "        net use Z: \\\\${IP}\\${SAMBA_SHARE_NAME} /user:${SAMBA_USER} <MatKhau> /persistent:yes"
fi
echo ""
log_warn "RAID0 không dự phòng: luôn 'sudo umount /DATA/nas && sudo poweroff' trước khi rút ổ."
