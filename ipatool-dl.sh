#!/usr/bin/env bash
# ipatool-dl.sh: menu tải IPA bằng majd/ipatool, lưu vào /DATA/nas/ipa
set -u

IPA_DIR="${IPA_DIR:-/DATA/nas/ipa}"
IPATOOL="${IPATOOL:-ipatool}"
# ipatool trên Linux bắt buộc có passphrase: dùng sẵn một chuỗi cố định để khỏi phải gõ
PASS="${IPATOOL_PASSPHRASE:-ipatool}"
PAGE="${PAGE:-50}"   # số phiên bản hiện mỗi lượt
JOBS="${JOBS:-5}"    # số lần tra song song
RETRY="${RETRY:-5}"  # số lần thử khi tải lỗi

die() { echo "Lỗi: $*" >&2; exit 1; }
for c in "$IPATOOL" jq python3; do
    command -v "$c" >/dev/null 2>&1 || die "không tìm thấy '$c'"
done
mkdir -p "$IPA_DIR" && [[ -w "$IPA_DIR" ]] || die "không ghi được vào $IPA_DIR"

ipa() { "$IPATOOL" "$@" --keychain-passphrase "$PASS"; }
# Gọi lấy JSON: không hỏi gì, lỗi cũng nằm trong output
ipa_json() { ipa "$@" --non-interactive --format json 2>&1; }

# Tải, mạng đứt thì thử lại. Giữ nguyên -o nên ipatool tải tiếp từ file .tmp
dl() {
    local n
    for (( n=1; n<=RETRY; n++ )); do
        ipa download "$@" && return
        (( n < RETRY )) && { echo "[!] Lỗi tải, thử lại lần $((n+1))/$RETRY sau 10 giây (Ctrl+C để dừng)"; sleep 10; }
    done
    return 1
}

confirm() { local a; read -rp "$1 [y/N]: " a; [[ "$a" == [Yy] ]]; }

# Đọc số từ 1..$1 vào CHOICE; 0 hoặc nhập sai thì trả về lỗi
choose() {
    read -rp "Chọn STT (0 = quay lại): " CHOICE
    [[ "$CHOICE" =~ ^[1-9][0-9]{0,3}$ ]] && (( CHOICE <= $1 ))
}

print_min_ios() {
    python3 - "$1" <<'PY'
import plistlib, re, sys, zipfile
try:
    with zipfile.ZipFile(sys.argv[1]) as z:
        name = next(n for n in z.namelist() if re.fullmatch(r'Payload/[^/]+\.app/Info\.plist', n))
        d = plistlib.loads(z.read(name))
    print('  Phiên bản app  :', d.get('CFBundleShortVersionString', '?'))
    print('  iOS tối thiểu  :', d.get('MinimumOSVersion', '?'))
except Exception as e:
    print('  [!] Không đọc được Info.plist:', e)
PY
}

# Kết quả trả qua biến BUNDLE, VERSION (không dùng $(...) vì sẽ nuốt mất bảng)
search_app() {
    local name json i
    local -a rows
    read -rp "Nhập tên ứng dụng: " name
    [[ -n "$name" ]] || return 1

    json="$(ipa_json search "$name" --limit 10)"
    mapfile -t rows < <(jq -r '.apps[]? | [.bundleID, .version, .name] | @tsv' <<<"$json" 2>/dev/null)
    if (( ${#rows[@]} == 0 )); then
        echo "  [!] Không tìm thấy. ipatool trả về: $json"
        return 1
    fi

    echo
    for i in "${!rows[@]}"; do
        IFS=$'\t' read -r BUNDLE VERSION name <<<"${rows[i]}"
        printf '%-3d %s (%s)\n    %s\n' "$((i+1))" "$name" "$VERSION" "$BUNDLE"
    done
    choose "${#rows[@]}" || return 1
    IFS=$'\t' read -r BUNDLE VERSION name <<<"${rows[CHOICE-1]}"
    echo "Đã chọn: $name | $BUNDLE | bản mới nhất $VERSION"
}

# Tra số phiên bản của một ID, có rồi thì thôi
fetch_version() {
    local v
    [[ -s "$CACHE/$1" ]] && return
    v="$(ipa_json get-version-metadata -b "$BUNDLE" --external-version-id "$1" | jq -r '.displayVersion // empty' 2>/dev/null)"
    [[ -n "$v" ]] && echo "$v" > "$CACHE/$1"
}

# Liệt kê mỗi lượt $PAGE bản (mới trước), đặt VID và VERSION
pick_version() {
    local json i end total shown=0
    local -a ids
    json="$(ipa_json list-versions -b "$BUNDLE")"
    # ipatool trả ID từ cũ đến mới nên đảo lại
    mapfile -t ids < <(jq -r '.externalVersionIdentifiers // [] | reverse | .[]' <<<"$json" 2>/dev/null)
    total=${#ids[@]}
    if (( total == 0 )); then
        echo "  [!] Không lấy được phiên bản. ipatool trả về: $json"
        return 1
    fi
    CACHE="$IPA_DIR/.cache"
    mkdir -p "$CACHE" || return 1

    while true; do
        if (( shown < total )); then
            end=$(( shown + PAGE < total ? shown + PAGE : total ))
            echo "Đang tra bản $((shown+1))-$end / $total..."
            for (( i=shown; i<end; i++ )); do
                fetch_version "${ids[i]}" &
                (( (i-shown+1) % JOBS == 0 )) && wait
            done
            wait
            for (( i=shown; i<end; i++ )); do
                printf '%-4d %-12s (ID %s)\n' "$((i+1))" "$(cat "$CACHE/${ids[i]}" 2>/dev/null || echo '?')" "${ids[i]}"
            done
            shown=$end
        fi

        read -rp "Nhập STT (m = xem thêm, 0 = quay lại): " CHOICE || return 1
        [[ "$CHOICE" == m ]] && continue
        [[ "$CHOICE" =~ ^[1-9][0-9]{0,5}$ ]] && (( CHOICE <= shown )) && break
        return 1
    done

    VID="${ids[CHOICE-1]}"
    VERSION="$(cat "$CACHE/$VID" 2>/dev/null || echo "id$VID")"
}

download_flow() {
    local out
    local -a old extra=()
    search_app || return

    old=("$IPA_DIR/${BUNDLE}"_*.ipa)
    if [[ -e "${old[0]}" ]]; then
        echo "[!] Bundle này đã có file:"
        printf '    %s\n' "${old[@]}"
        confirm "Vẫn tải tiếp?" || return
    fi

    if confirm "Tìm phiên bản khác (bản cũ)?"; then
        pick_version || return
        extra=(--external-version-id "$VID")
    fi

    out="$IPA_DIR/${BUNDLE}_${VERSION//[^A-Za-z0-9._-]/_}.ipa"
    if [[ -e "$out" ]]; then
        confirm "$out đã tồn tại, ghi đè?" || return
    else
        confirm "Tải $BUNDLE $VERSION?" || return
    fi

    # Không dùng --non-interactive ở đây để ipatool hiện thanh tiến trình
    if dl -b "$BUNDLE" "${extra[@]}" --purchase -o "$out" && [[ -f "$out" ]]; then
        echo "✓ Đã tải: $out ($(du -h "$out" | cut -f1))"
        print_min_ios "$out"
    else
        echo "✗ Tải thất bại (xem lỗi ở trên)."
    fi
}

min_ios() {
    python3 - "$1" <<'PY'
import plistlib, re, sys, zipfile
with zipfile.ZipFile(sys.argv[1]) as z:
    name = next(n for n in z.namelist() if re.fullmatch(r'Payload/[^/]+\.app/Info\.plist', n))
    print(plistlib.loads(z.read(name))['MinimumOSVersion'])
PY
}

# Tìm bản mới nhất có iOS tối thiểu <= iOS của máy.
# shortcut: chia đôi nên giả định iOS tối thiểu chỉ tăng theo thời gian; app nào không vậy thì chọn tay
find_compatible() {
    local ios json tmp lo hi mid min best=-1 bestmin="" out ver
    local -a ids
    search_app || return
    read -rp "iOS của máy (vd 12.5.7): " ios
    [[ "$ios" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]] || { echo "  [!] Sai định dạng."; return; }

    json="$(ipa_json list-versions -b "$BUNDLE")"
    mapfile -t ids < <(jq -r '.externalVersionIdentifiers // [] | reverse | .[]' <<<"$json" 2>/dev/null)
    (( ${#ids[@]} )) || { echo "  [!] Không lấy được phiên bản: $json"; return; }
    confirm "Sẽ tải thử tối đa khoảng 10 file IPA đầy đủ (tốn băng thông). Tiếp tục?" || return

    CACHE="$IPA_DIR/.cache"
    mkdir -p "$CACHE" && tmp="$(mktemp -d "$IPA_DIR/.probe.XXXXXX")" || return

    lo=0; hi=$(( ${#ids[@]} - 1 )); mid=0   # thử bản mới nhất trước
    while (( lo <= hi )); do
        VID="${ids[mid]}"
        min="$(cat "$CACHE/$VID.minos" 2>/dev/null)"
        if [[ -z "$min" ]]; then
            echo "Tải thử ID $VID..."
            if ! dl -b "$BUNDLE" --external-version-id "$VID" --purchase -o "$tmp/$VID.ipa" \
                || ! min="$(min_ios "$tmp/$VID.ipa")"; then
                echo "✗ Không tải hoặc không đọc được bản này, dừng dò."
                rm -rf "$tmp"; return
            fi
            echo "$min" > "$CACHE/$VID.minos"
        fi
        echo "  ID $VID cần iOS $min"
        if [[ "$(printf '%s\n%s\n' "$min" "$ios" | sort -V | head -n1)" == "$min" ]]; then
            (( best >= 0 )) && rm -f "$tmp/${ids[best]}.ipa"
            best=$mid; bestmin=$min; hi=$(( mid - 1 ))
        else
            rm -f "$tmp/$VID.ipa"; lo=$(( mid + 1 ))
        fi
        mid=$(( (lo + hi) / 2 ))
    done

    if (( best < 0 )); then
        echo "Không có bản nào chạy được trên iOS $ios."
    else
        VID="${ids[best]}"
        # Kết quả lấy từ cache thì chưa có file, tải bây giờ
        if [[ ! -f "$tmp/$VID.ipa" ]]; then
            dl -b "$BUNDLE" --external-version-id "$VID" --purchase -o "$tmp/$VID.ipa" || { rm -rf "$tmp"; return; }
        fi
        fetch_version "$VID"
        ver="$(cat "$CACHE/$VID" 2>/dev/null || echo "id$VID")"
        out="$IPA_DIR/${BUNDLE}_${ver//[^A-Za-z0-9._-]/_}_iOS${bestmin}.ipa"
        mv -f "$tmp/$VID.ipa" "$out" && echo "✓ Bản mới nhất chạy được: $ver (cần iOS $bestmin) -> $out"
    fi
    rm -rf "$tmp"
}

main() {
    local info c
    info="$(ipa_json auth info)" || {
        echo "$info"
        die "chưa đăng nhập hoặc sai passphrase. Đăng nhập: $IPATOOL auth login -e <Apple ID> --keychain-passphrase $PASS"
    }

    while true; do
        printf '\n=== ipatool-dl ===\n1. Tìm và tải IPA\n2. Tìm bản mới nhất chạy được trên iOS của bạn\n0. Thoát\n'
        read -rp "Chọn: " c || break
        case "$c" in
            1) download_flow ;;
            2) find_compatible ;;
            0) break ;;
            *) echo "Lựa chọn không hợp lệ." ;;
        esac
    done
}

main
