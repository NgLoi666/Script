#!/bin/bash
set -e

TARGET_USER="${SUDO_USER:-$USER}"
TARGET_HOME="$(eval echo ~"$TARGET_USER")"

echo ">>> [1/7] Cập nhật hệ thống và cài đặt dependencies cơ bản..."
sudo apt update && sudo apt upgrade -y
sudo apt install -y \
    build-essential cmake git clang lld pkg-config \
    libssl-dev libglib2.0-dev libpixman-1-dev libfdt-dev \
    libvulkan-dev vulkan-tools mesa-vulkan-drivers \
    libdrm-dev libepoxy-dev python3 python3-pip

echo ">>> [2/7] Kiểm tra yêu cầu phần cứng..."
if ! egrep -q 'vmx|svm' /proc/cpuinfo; then
    echo "CẢNH BÁO: CPU không hỗ trợ virtualization (VT-x/AMD-V)."
fi
if ! grep -q avx2 /proc/cpuinfo; then
    echo "CẢNH BÁO: CPU không hỗ trợ AVX2."
fi
if ! lspci | grep -iq 'vga.*amd\|display.*amd'; then
    echo "CẢNH BÁO: reims-vgpu tối ưu cho AMD GPU (cần /dev/udmabuf)."
    echo "         GPU hiện tại có thể không chạy được tăng tốc."
fi

echo ">>> [3/7] Cài đặt Rust toolchain (qua rustup)..."
if ! command -v rustc &> /dev/null; then
    curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y
    source "$HOME/.cargo/env"
else
    echo "Rust đã được cài đặt, bỏ qua."
fi

if ! grep -q 'cargo/env' "$HOME/.bashrc" 2>/dev/null; then
    echo 'source "$HOME/.cargo/env"' >> "$HOME/.bashrc"
fi

echo ">>> [4/7] Clone repository reims-vgpu..."
cd "$TARGET_HOME"
if [ ! -d "reims-vgpu" ]; then
    git clone https://github.com/steelbrain/reims-vgpu.git
fi
cd reims-vgpu
git pull

echo ">>> [5/7] Chạy script cài đặt chính thức từ repo..."
chmod +x scripts/install-ctl.sh
./scripts/install-ctl.sh

echo ">>> [6/7] Thiết lập kernel parameters cho KVM..."
echo "vm.max_map_count=2097152" | sudo tee /etc/sysctl.d/99-reims-vgpu.conf
sudo sysctl --system

if ! groups "$TARGET_USER" | grep -q "\bkvm\b"; then
    sudo usermod -aG kvm "$TARGET_USER"
    echo "Đã thêm $TARGET_USER vào group kvm."
fi

echo ">>> [7/7] Kiểm tra reims-ctl..."
if ! command -v reims-ctl &> /dev/null; then
    echo "LỖI: reims-ctl không có trong PATH."
    echo "     Kiểm tra lại install-ctl.sh, hoặc thêm ~/.cargo/bin vào PATH."
    exit 1
fi
echo "Đã tìm thấy reims-ctl: $(command -v reims-ctl)"

echo ""#!/bin/bash
set -e

echo ">>> [1/5] Cập nhật hệ thống và cài đặt dependencies cơ bản..."
sudo apt update && sudo apt upgrade -y
sudo apt install -y \
    build-essential cmake git clang lld pkg-config \
    libssl-dev libglib2.0-dev libpixman-1-dev libfdt-dev \
    libvulkan-dev vulkan-tools mesa-vulkan-drivers \
    libdrm-dev libepoxy-dev python3 python3-pip

echo ">>> [2/5] Cài đặt Rust toolchain (qua rustup)..."
if ! command -v rustc &> /dev/null; then
    curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y
    source "$HOME/.cargo/env"
else
    echo "Rust đã được cài đặt, bỏ qua."
fi

# Đảm bảo ~/.cargo/bin có trong PATH của các phiên làm việc mới
if ! grep -q 'cargo/env' "$HOME/.bashrc" 2>/dev/null; then
    echo 'source "$HOME/.cargo/env"' >> "$HOME/.bashrc"
fi

echo ">>> [3/5] Clone repository reims-vgpu..."
if [ ! -d "reims-vgpu" ]; then
    git clone https://github.com/steelbrain/reims-vgpu.git
    cd reims-vgpu
else
    cd reims-vgpu
    git pull
fi

echo ">>> [4/5] Chạy script cài đặt chính thức từ repo..."
chmod +x scripts/install-ctl.sh
./scripts/install-ctl.sh

echo ">>> [5/5] Thiết lập kernel parameters cho KVM..."
# Tăng vm.max_map_count để tránh lỗi memory mapping khi chạy VM (guest tối đa ~30 GiB)
echo "vm.max_map_count=2097152" | sudo tee /etc/sysctl.d/99-reims-vgpu.conf
sudo sysctl --system

# Thêm user vào group kvm (cần cho /dev/kvm và /dev/udmabuf trên AMD GPU)
if ! groups "$USER" | grep -q "\bkvm\b"; then
    sudo usermod -aG kvm "$USER"
    echo "Đã thêm $USER vào group kvm."
fi

echo ">>> HOÀN TẤT CÀI ĐẶT REIMS-VGPU!"
echo ">>> Vui lòng ĐĂNG XUẤT và ĐĂNG NHẬP LẠI để các thay đổi có hiệu lực."
echo ">>> Sau đó, kiểm tra bằng lệnh: reims-ctl doctor"
echo ">>> Tạo VM: reims-ctl create mac --macos tahoe --start"
echo ">>> HOÀN TẤT CÀI ĐẶT REIMS-VGPU!"
echo ">>> Vui lòng ĐĂNG XUẤT và ĐĂNG NHẬP LẠI để các thay đổi có hiệu lực."
echo ">>> Sau khi đăng nhập lại, kiểm tra bằng:"
echo ">>>   reims-ctl doctor"
echo ">>>   reims-ctl gpus      # xem GPU có thể gán cho VM"
echo ">>> Tạo VM:"
echo ">>>   reims-ctl create mac --macos tahoe --start"
echo ""
echo "⚠️  QUAN TRỌNG — SAU KHI CÀI macOS LẦN ĐẦU:"
echo "    Nếu macOS khởi động và kẹt ở màn hình hình nền (không có menu bar/Dock),"
echo "    bạn PHẢI chạy lệnh sau trong Terminal của macOS (hoặc Recovery Terminal):"
echo ""
echo "    sudo defaults write /Library/Preferences/.GlobalPreferences METAL_ERROR_MODE -int 5"
echo ""
echo "    Sau đó khởi động lại VM. Nếu vẫn kẹt, làm theo hướng dẫn Recovery:"
echo "    cd /Volumes/*Data/Library/Preferences"
echo "    defaults write \"\$PWD/.GlobalPreferences\" METAL_ERROR_MODE -int 5"
echo "    chmod 644 .GlobalPreferences.plist"
echo "    reboot"