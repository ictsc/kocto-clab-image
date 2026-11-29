#!/bin/bash
# ビルド用のVMの状態を消して電源を切る。問題VMの初回起動を、まだ起動していないイメージと同じにする。
set -euo pipefail

echo "KOCTO_BUILD STEP Cleaning up"
systemctl stop docker.service docker.socket containerd.service
# engine-idなどはVMごとに作られるべきもの。
rm -rf /var/lib/docker /var/lib/containerd

rm -f /etc/apt/apt.conf.d/50kocto-snapshot
apt-get clean
rm -rf /var/lib/apt/lists/*

cloud-init clean --logs --seed --machine-id
# cloud-initは「uninitialized」を書くが、それだとsystemdが初回起動とみなし、ルートが読み取り専用のうちに
# preset-allを試みて失敗する。配布元のイメージと同じく空にし、起動時にIDを作らせる。
: >/etc/machine-id
rm -f /etc/ssh/ssh_host_*
rm -rf /var/lib/dhcp/* /var/lib/systemd/network/* /tmp/* /var/tmp/* /root/.bash_history
journalctl --rotate >/dev/null 2>&1 || true
rm -rf /var/log/journal/*
find /var/log -type f -exec truncate -s 0 {} +

# 空き領域を返し、qcow2へ変換したときに小さくする。
fstrim --verbose --all
sync
echo "KOCTO_BUILD OK"
systemctl poweroff
