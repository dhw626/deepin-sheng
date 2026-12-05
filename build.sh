#!/usr/bin/env bash
# 构建 deepin 23.1 arm64 rootfs -> sparse img（全离线注入，不用 chroot）
set -euo pipefail

ISO_URL="${ISO_URL:-https://cdimage.deepin.com/releases/23.1/arm64/deepin-desktop-community-23.1-arm64.iso}"
IMAGE_SIZE="${IMAGE_SIZE:-20G}"
USER_NAME="${USER_NAME:-sheng}"
USER_PASS="${USER_PASS:-password}"

echo "== 1/8 下载 ISO"
curl -L --retry 5 --retry-all-errors -o deepin.iso "$ISO_URL"
ls -lh deepin.iso

echo "== 2/8 安装工具"
apt-get update -qq
apt-get install -y -qq squashfs-tools xorriso e2fsprogs android-sdk-libsparse-utils openssl

echo "== 3/8 提取 squashfs"
xorriso -osirrox on -indev deepin.iso -find / -name '*.squashfs' 2>/dev/null | tr -d "'" > sq.list || true
SQ=$(grep -m1 -E 'filesystem\.squashfs$' sq.list | head -1 || true)
[ -n "$SQ" ] || SQ=$(head -1 sq.list)
SQ=${SQ#/}
echo "选中: $SQ"
rm -f rootfs.squashfs
xorriso -osirrox on -indev deepin.iso -extract "/$SQ" rootfs.squashfs

echo "== 4/8 解包"
rm -rf rootfs
unsquashfs -d rootfs rootfs.squashfs
du -sh rootfs

echo "== 5/8 注入 sheng 内核 + 固件（dpkg-deb 解包，不执行 postinst）"
curl -L --retry 5 --retry-all-errors -o linux.deb \
  https://github.com/ianchb/sm8550-mainline/releases/download/7.3.4/linux-xiaomi-sheng.deb
curl -L --retry 5 --retry-all-errors -o firmware.deb \
  https://github.com/alghiffaryfa19/Linux-xiaomi-sheng/releases/download/kernel-7.3.4/firmware-xiaomi-sheng.deb
dpkg-deb -x linux.deb rootfs
dpkg-deb -x firmware.deb rootfs
echo "内核模块:"; ls rootfs/lib/modules
echo "GPU 固件:"; ls rootfs/lib/firmware/qcom/sm8550* 2>/dev/null | head -5 || true
ls rootfs/lib/firmware/qcom/ 2>/dev/null | grep -iE 'a740|adreno' | head -5 || true

echo "== 6/8 离线定制（passwd/fstab/systemd/自检脚本）"
HASH=$(openssl passwd -6 "$USER_PASS")

# 基础文件
echo deepin-sheng > rootfs/etc/hostname
printf '127.0.0.1\tlocalhost deepin-sheng\n' > rootfs/etc/hosts
printf 'PARTLABEL=linux  /  ext4  defaults,noatime,errors=remount-ro  0 1\n' > rootfs/etc/fstab

# 用户 sheng
if ! grep -q "^${USER_NAME}:" rootfs/etc/passwd; then
  echo "${USER_NAME}:x:1000:1000::/home/${USER_NAME}:/bin/bash" >> rootfs/etc/passwd
  echo "${USER_NAME}:x:1000:" >> rootfs/etc/group
  echo "${USER_NAME}:${HASH}:19400:0:99999:7:::" >> rootfs/etc/shadow
fi
# sudo 组
mkdir -p rootfs/etc/sudoers.d
echo "${USER_NAME} ALL=(ALL:ALL) ALL" > "rootfs/etc/sudoers.d/90-${USER_NAME}"
chmod 440 "rootfs/etc/sudoers.d/90-${USER_NAME}"
# 附加组（video/audio/input/render）
for g in video audio input render netdev; do
  if grep -q "^${g}:" rootfs/etc/group; then
    sed -i "s/^${g}:\([^:]*\):\([0-9]*\):.*/${g}:\1:\2:${USER_NAME}/" rootfs/etc/group
  fi
done
# root 密码
sed -i "s|^root:[^:]*:|root:${HASH}:|" rootfs/etc/shadow

# home 目录骨架
mkdir -p "rootfs/home/${USER_NAME}"
if [ -d rootfs/etc/skel ]; then cp -a rootfs/etc/skel/. "rootfs/home/${USER_NAME}/" 2>/dev/null || true; fi
chown -R 1000:1000 "rootfs/home/${USER_NAME}" 2>/dev/null || true

# systemd 启用（符号链接方式，不依赖 chroot）
mkdir -p rootfs/etc/systemd/system/multi-user.target.wants rootfs/etc/systemd/system/graphical.target.wants
for u in NetworkManager; do
  [ -f "rootfs/usr/lib/systemd/system/${u}.service" ] && \
    ln -sf "/usr/lib/systemd/system/${u}.service" "rootfs/etc/systemd/system/multi-user.target.wants/${u}.service"
done
for u in ddm; do
  [ -f "rootfs/usr/lib/systemd/system/${u}.service" ] && \
    ln -sf "/usr/lib/systemd/system/${u}.service" "rootfs/etc/systemd/system/graphical.target.wants/${u}.service"
done
rm -f rootfs/etc/systemd/system/display-manager.service
[ -f rootfs/usr/lib/systemd/system/ddm.service ] && \
  ln -sf /usr/lib/systemd/system/ddm.service rootfs/etc/systemd/system/display-manager.service

# 首启自检脚本
cat > rootfs/usr/local/bin/sheng-gpu-check <<'EOS'
#!/bin/bash
echo "== kernel";  uname -a
echo "== msm/drm dmesg"; dmesg 2>/dev/null | grep -iE 'msm|adreno|kgsl|drm' | tail -25
echo "== mesa / drm 版本"; dpkg-query -W -f='${Package} ${Version}\n' 2>/dev/null | grep -Ei 'mesa|libdrm' | sort
echo "== Vulkan"; command -v vulkaninfo >/dev/null && vulkaninfo --summary 2>&1 | head -40 || echo "无 vulkaninfo"
echo "== GL";     command -v glxinfo >/dev/null && glxinfo -B 2>&1 | head -25 || echo "无 glxinfo（需图形会话）"
echo "== /dev/dri"; ls -l /dev/dri 2>/dev/null || echo "不存在（仅软渲染）"
EOS
chmod 755 rootfs/usr/local/bin/sheng-gpu-check

# mesa 版本报告（离线读 dpkg status）
echo "=== mesa / drm / vulkan 相关包 ==="
awk '/^Package: /{p=$2} /^Version: /{v=$2; if (p ~ /mesa|libdrm|vulkan|libgl/) print p"\t"v}' rootfs/var/lib/dpkg/status | sort -u | tee mesa-report.txt

rm -f rootfs/etc/machine-id rootfs/var/lib/dbus/machine-id

echo "== 7/8 打包"
RM=$(du -sm rootfs | cut -f1); IM=$(echo "$IMAGE_SIZE" | sed 's/G$//')
echo "rootfs=${RM}MiB 镜像=${IM}GiB"
[ "$RM" -le $((IM*1024-1024)) ] || { echo "::error::rootfs 超过镜像上限"; exit 1; }
rm -f rootfs.img rootfs.sparse.img
mke2fs -t ext4 -d rootfs -F -m 0 -L linux rootfs.img "$IMAGE_SIZE"
img2simg rootfs.img rootfs.sparse.img
ls -lh rootfs.img rootfs.sparse.img
sha256sum rootfs.sparse.img | tee rootfs.sparse.sha256

echo "== 8/8 完成"
