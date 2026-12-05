#!/usr/bin/env bash
# 在 ubuntu-24.04-arm runner 上构建 deepin rootfs -> sparse img
set -euo pipefail

ISO_URL="${ISO_URL:-https://cdimage.deepin.com/releases/23.1/arm64/deepin-desktop-community-23.1-arm64.iso}"
IMAGE_SIZE="${IMAGE_SIZE:-16G}"
USER_NAME="${USER_NAME:-sheng}"
USER_PASS="${USER_PASS:-password}"
MESA_MODE="${MESA_MODE:-report}"      # report | build | skip

echo "== 1/8 下载 ISO"
curl -L --retry 5 --retry-all-errors -o deepin.iso "$ISO_URL"
ls -lh deepin.iso

echo "== 2/8 安装工具"
apt-get update -qq
apt-get install -y -qq squashfs-tools xorriso e2fsprogs android-sdk-libsparse-utils

echo "== 3/8 提取 squashfs"
xorriso -osirrox on -indev deepin.iso -find / -name '*.squashfs' 2>/dev/null | tr -d "'" > sq.list || true
sort -u sq.list | grep -v '^$' || true
SQ=$(grep -m1 -E 'filesystem\.squashfs$' sq.list | head -1 || true)
[ -n "$SQ" ] || SQ=$(head -1 sq.list)
SQ=${SQ#/}
echo "选中: $SQ"
rm -f rootfs.squashfs
xorriso -osirrox on -indev deepin.iso -extract "/$SQ" rootfs.squashfs
ls -lh rootfs.squashfs

echo "== 4/8 解包 rootfs"
rm -rf rootfs
unsquashfs -d rootfs rootfs.squashfs
du -sh rootfs

echo "== 5/8 取 sheng 内核与固件"
curl -L --retry 5 --retry-all-errors -o /tmp/linux.deb \
  https://github.com/ianchb/sm8550-mainline/releases/download/7.3.4/linux-xiaomi-sheng.deb
curl -L --retry 5 --retry-all-errors -o /tmp/firmware.deb \
  https://github.com/alghiffaryfa19/Linux-xiaomi-sheng/releases/download/kernel-7.3.4/firmware-xiaomi-sheng.deb
ls -lh /tmp/linux.deb /tmp/firmware.deb

echo "== 6/8 定制 rootfs（含 mesa/GPU 探测）"
mount --bind /dev rootfs/dev
mount -t proc proc rootfs/proc
mount -t sysfs sys rootfs/sys
cp /tmp/linux.deb /tmp/firmware.deb rootfs/tmp/

cat > rootfs/tmp/setup.sh <<'EOS'
#!/bin/bash
set -x
export DEBIAN_FRONTEND=noninteractive
dpkg -x /tmp/linux.deb /
dpkg -x /tmp/firmware.deb /
echo deepin-sheng > /etc/hostname
printf '127.0.0.1 localhost deepin-sheng\n' > /etc/hosts
printf 'PARTLABEL=linux  /  ext4  defaults,noatime,errors=remount-ro  0 1\n' > /etc/fstab

id __USER__ >/dev/null 2>&1 || useradd -m -s /bin/bash -G sudo,video,audio,input,render,netdev __USER__
echo '__USER__:__PASS__' | chpasswd
echo 'root:__PASS__' | chpasswd
systemctl enable NetworkManager 2>/dev/null || true
systemctl set-default graphical.target 2>/dev/null || true
systemctl enable ddm 2>/dev/null || true
systemctl disable lightdm 2>/dev/null || true
rm -f /etc/machine-id /var/lib/dbus/machine-id

# ---------- mesa / Adreno 740 ----------
apt-get update -y >/tmp/apt.log 2>&1 || true
apt-get install -y --no-install-recommends \
  mesa-utils mesa-vulkan-drivers libgl1-mesa-dri vulkan-tools libdrm-tests >>/tmp/apt.log 2>&1 || true
{
  echo "# mesa / drm 版本清单"
  dpkg-query -W -f='${Package}\t${Version}\n' 2>/dev/null \
    | grep -Ei 'mesa|libdrm|libgl|vulkan|wayland' | sort
} | tee /root/mesa-versions.txt

cat > /usr/local/bin/sheng-gpu-check <<'EOS2'
#!/bin/bash
echo "== kernel";  uname -a
echo "== msm/drm 相关 dmesg"; dmesg 2>/dev/null | grep -iE 'msm|adreno|kgsl|drm' | tail -25
echo "== mesa 版本"; dpkg-query -W -f='${Package} ${Version}\n' 2>/dev/null | grep -Ei 'mesa|libdrm' | sort
echo "== Vulkan";  command -v vulkaninfo >/dev/null && vulkaninfo --summary 2>&1 | head -40 || echo "无 vulkaninfo"
echo "== GL";      command -v glxinfo >/dev/null && DISPLAY=:0 glxinfo -B 2>&1 | head -25 || echo "无 glxinfo（需在图形会话内跑）"
echo "== 设备节点"; ls -l /dev/dri 2>/dev/null || echo "/dev/dri 不存在（zink/llvmpipe 模式）"
EOS2
chmod +x /usr/local/bin/sheng-gpu-check
rm -f /tmp/linux.deb /tmp/firmware.deb
ls /lib/modules
EOS

sed -i "s/__USER__/${USER_NAME}/g; s/__PASS__/${USER_PASS}/g" rootfs/tmp/setup.sh
chroot rootfs /bin/bash /tmp/setup.sh

# 可选：chroot 内源码构建 upstream mesa（针对 a7xx）
if [ "$MESA_MODE" = "build" ]; then
  echo "== 6b/8 源码构建 mesa（freedreno only）"
  cat > rootfs/tmp/mesa.sh <<'EOS3'
#!/bin/bash
set -eux
export DEBIAN_FRONTEND=noninteractive
apt-get install -y --no-install-recommends \
  meson ninja-build gcc g++ pkg-config python3-mako python3-yaml \
  libdrm-dev libx11-dev libxext-dev libxrandr-dev libxfixes-dev libxshmfence-dev \
  libxxf86vm-dev libxcb1-dev libxcb-dri2-0-dev libxcb-dri3-dev libxcb-present-dev \
  libxcb-sync-dev libxcb-glx0-dev libxcb-shm0-dev libwayland-dev wayland-protocols \
  libzstd-dev zlib1g-dev libexpat1-dev libudev-dev bison flex || true
cd /tmp
MESA_VER=25.0.7
curl -L --retry 3 -o mesa.tar.xz https://archive.mesa3d.org/mesa-${MESA_VER}.tar.xz
tar xf mesa.tar.xz && cd mesa-${MESA_VER}
meson setup build \
  -Dgallium-drivers=freedreno -Dvulkan-drivers=freedreno \
  -Dplatforms=x11,wayland -Dglx=dri -Dgbm=enabled -Dllvm=disabled \
  -Dbuildtype=release -Dstrip=true --prefix=/usr
ninja -C build -j"$(nproc)"
ninja -C build install
ldconfig
dpkg-query -W -f='${Package} ${Version}\n' mesa-vulkan-drivers 2>/dev/null
EOS3
  chroot rootfs /bin/bash /tmp/mesa.sh || echo "::warning::mesa 源码构建失败，保留发行版自带版本"
  rm -f rootfs/tmp/mesa.sh
fi

rm -f rootfs/tmp/setup.sh
umount -l rootfs/dev rootfs/proc rootfs/sys || true

echo "== 7/8 打包 ext4 + sparse"
RM=$(du -sm rootfs | cut -f1)
IM=$(echo "$IMAGE_SIZE" | sed 's/G$//')
echo "rootfs=${RM}MiB  目标镜像=${IM}GiB"
if [ "$RM" -gt $((IM * 1024 - 1024)) ]; then
  echo "::error::rootfs ${RM}MiB 超过镜像上限，请调大 IMAGE_SIZE"
  exit 1
fi
rm -f rootfs.img rootfs.sparse.img
mke2fs -t ext4 -d rootfs -F -m 0 -L linux rootfs.img "$IMAGE_SIZE"
img2simg rootfs.img rootfs.sparse.img
ls -lh rootfs.img rootfs.sparse.img
sha256sum rootfs.sparse.img | tee rootfs.sparse.sha256
echo "== 8/8 完成"
