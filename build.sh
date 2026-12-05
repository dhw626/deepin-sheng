#!/usr/bin/env bash
# 在 ubuntu-24.04-arm runner 上构建 deepin rootfs -> sparse img
set -euo pipefail

ISO_URL="${ISO_URL:-https://cdimage.deepin.com/releases/23.1/arm64/deepin-desktop-community-23.1-arm64.iso}"
IMAGE_SIZE="${IMAGE_SIZE:-16G}"
USER_NAME="${USER_NAME:-sheng}"
USER_PASS="${USER_PASS:-password}"

echo "== 1/7 下载 ISO"
curl -L --retry 5 --retry-all-errors -o deepin.iso "$ISO_URL"
ls -lh deepin.iso

echo "== 2/7 安装工具"
apt-get update -qq
apt-get install -y -qq squashfs-tools xorriso e2fsprogs android-sdk-libsparse-utils

echo "== 3/7 提取 squashfs"
xorriso -osirrox on -indev deepin.iso -find / -name '*.squashfs' 2>/dev/null | tr -d "'" > sq.list || true
sort -u sq.list | grep -v '^$' || true
SQ=$(grep -m1 -E 'filesystem\.squashfs$' sq.list | head -1 || true)
[ -n "$SQ" ] || SQ=$(head -1 sq.list)
SQ=${SQ#/}
echo "选中: $SQ"
rm -f rootfs.squashfs
xorriso -osirrox on -indev deepin.iso -extract "/$SQ" rootfs.squashfs
ls -lh rootfs.squashfs

echo "== 4/7 解包 rootfs"
rm -rf rootfs
unsquashfs -d rootfs rootfs.squashfs
du -sh rootfs

echo "== 5/7 取 sheng 内核与固件"
curl -L --retry 5 --retry-all-errors -o /tmp/linux.deb \
  https://github.com/ianchb/sm8550-mainline/releases/download/7.3.4/linux-xiaomi-sheng.deb
curl -L --retry 5 --retry-all-errors -o /tmp/firmware.deb \
  https://github.com/alghiffaryfa19/Linux-xiaomi-sheng/releases/download/kernel-7.3.4/firmware-xiaomi-sheng.deb
ls -lh /tmp/linux.deb /tmp/firmware.deb

echo "== 6/7 定制 rootfs"
mount --bind /dev rootfs/dev
mount -t proc proc rootfs/proc
mount -t sysfs sys rootfs/sys
cp /tmp/linux.deb /tmp/firmware.deb rootfs/tmp/

cat > rootfs/tmp/setup.sh <<'EOS'
#!/bin/bash
set -x
export DEBIAN_FRONTEND=noninteractive
# 内核模块 + 固件（只解包，不跑 postinst，避免 initramfs 生成）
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

# 清 live 痕迹
rm -f /etc/machine-id /var/lib/dbus/machine-id
rm -f /tmp/linux.deb /tmp/firmware.deb
ls /lib/modules
EOS
sed -i "s/__USER__/${USER_NAME}/g; s/__PASS__/${USER_PASS}/g" rootfs/tmp/setup.sh
chroot rootfs /bin/bash /tmp/setup.sh
rm -f rootfs/tmp/setup.sh
umount -l rootfs/dev rootfs/proc rootfs/sys || true

echo "== 7/7 打包 ext4 + sparse"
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
