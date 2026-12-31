#!/bin/bash
set -e

echo ">>> [1/6] Cập nhật hệ thống và cài đặt dependencies cơ bản..."
sudo apt update && sudo apt upgrade -y
sudo apt install -y \
    build-essential cmake git clang lld pkg-config \
    libssl-dev libvulkan-dev mesa-vulkan-drivers vulkan-tools \
    qemu-system-x86 qemu-utils python3 python3-pip python3-venv \
    curl wget

echo ">>> [2/6] Cài đặt Docker (từ kho chính thức)..."
if ! command -v docker &> /dev/null; then
    # Thêm GPG key và repository chính thức của Docker
    sudo install -m 0755 -d /etc/apt/keyrings
    curl -fsSL https://download.docker.com/linux/ubuntu/gpg | \
        sudo gpg --dearmor -o /etc/apt/keyrings/docker.gpg
    sudo chmod a+r /etc/apt/keyrings/docker.gpg
    echo \
      "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] \
      https://download.docker.com/linux/ubuntu \
      $(. /etc/os-release && echo "$VERSION_CODENAME") stable" | \
      sudo tee /etc/apt/sources.list.d/docker.list > /dev/null
    sudo apt update
    sudo apt install -y docker-ce docker-ce-cli containerd.io \
        docker-buildx-plugin docker-compose-plugin
    sudo systemctl enable --now docker
    # Thêm user vào group docker để chạy không cần sudo
    sudo usermod -aG docker "$USER"
    echo "Đã thêm $USER vào group docker."
else
    echo "Docker đã được cài đặt."
fi

echo ">>> [3/6] Kiểm tra yêu cầu phần cứng..."
if ! egrep -q 'vmx|svm' /proc/cpuinfo; then
    echo "CẢNH BÁO: CPU không hỗ trợ virtualization (VT-x/AMD-V)."
fi
if ! grep -q avx2 /proc/cpuinfo; then
    echo "CẢNH BÁO: CPU không hỗ trợ AVX2. Macbox yêu cầu AVX2[reference:2]."
fi

echo ">>> [4/6] Clone repository macbox..."
if [ ! -d "macbox" ]; then
    git clone https://github.com/0xdaniell/macbox.git
    cd macbox
else
    cd macbox
    git pull
fi

echo ">>> [5/6] Khởi tạo cấu hình và SSH key..."
chmod +x macbox
./macbox init

echo ">>> [6/6] Build GPU stack (quá trình này mất 20-60 phút)..."
./macbox build

echo ">>> HOÀN TẤT CÀI ĐẶT MACBOX!"
echo ">>> Vui lòng ĐĂNG XUẤT và ĐĂNG NHẬP LẠI để quyền docker có hiệu lực."
echo ">>> Sau đó, di chuyển vào thư mục macbox và làm theo hướng dẫn:"
echo ">>>   cd macbox"
echo ">>>   ./macbox doctor   # kiểm tra sức khỏe hệ thống"
echo ">>>   ./macbox create   # tạo VM (macOS sẽ được tải về từ Apple)"
echo ">>>   ./macbox up       # khởi động, truy cập http://127.0.0.1:6081/"