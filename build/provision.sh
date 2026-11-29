#!/bin/bash
# ビルド用のVMの中で、cloud-initのruncmdから一度だけ実行される。
# クラウドイメージを問題VM用に作り替え、最後の片付けと電源断はkocto-build-finish.serviceに任せる。
set -euo pipefail

SEED=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=versions.env
source "$SEED/versions.env"
export DEBIAN_FRONTEND=noninteractive

step() {
	echo "KOCTO_BUILD STEP $*" >/dev/ttyS0
}

step "Configuring apt snapshot $UBUNTU_SNAPSHOT"
echo "APT::Snapshot \"$UBUNTU_SNAPSHOT\";" >/etc/apt/apt.conf.d/50kocto-snapshot
apt-get update

step "Checking kernel $UBUNTU_KERNEL"
# カーネルはクラウドイメージのものを使う。版が変わっていたらversions.envを直す。
kernels=$(dpkg-query --show --showformat '${Package} ${db:Status-Status}\n' 'linux-image-[0-9]*' | awk '$2 == "installed" { print $1 }')
if [[ $kernels != "linux-image-$UBUNTU_KERNEL" ]]; then
	echo "Unexpected kernel packages: $kernels" >/dev/ttyS0
	exit 1
fi

step "Installing docker.io $DOCKER_VERSION"
apt-get install -y --no-install-recommends "docker.io=$DOCKER_VERSION" cloud-guest-utils

step "Removing automatic updates"
apt-get purge -y snapd unattended-upgrades
apt-get autoremove --purge -y
# 作問中にapt upgradeしても、問題の動作に関わるカーネルとコンテナ実行環境は変えない。
apt-mark hold "linux-image-$UBUNTU_KERNEL" "linux-modules-$UBUNTU_KERNEL" \
	linux-virtual linux-image-virtual linux-headers-virtual docker.io containerd runc
for unit in apt-daily.timer apt-daily-upgrade.timer motd-news.timer ua-timer.timer \
	update-notifier-download.timer update-notifier-motd.timer fwupd-refresh.timer; do
	systemctl mask "$unit"
done

step "Installing kocto files"
tar -C / --no-overwrite-dir -xpf "$SEED/payload.tar"
ln -sf /opt/bin/containerlab /usr/local/bin/containerlab
ln -sf /opt/bin/containerlab /usr/local/bin/clab
# netplanが作ったビルド用NICの設定は、MACが問題VMと合わない。
rm -f /etc/netplan/50-cloud-init.yaml

# ttyS0の自動ログインとsudoに使うcoreを作る（旧版のFlatcarと同じ名前）。
useradd --create-home --shell /bin/bash --groups adm,sudo,docker,systemd-journal core
passwd --lock core
install -m 0440 /dev/stdin /etc/sudoers.d/90-kocto-core <<<'core ALL=(ALL) NOPASSWD:ALL'
echo localhost >/etc/hostname
# ログイン時の案内のうち、ネットワークやビルド時の状態（更新の数、IPアドレスなど）を出すものを止める。
# 問題VMには古い情報になり、TCGではログインも遅くする。
for script in 10-help-text 50-landscape-sysinfo 50-motd-news 88-esm-announce 90-updates-available \
	91-contract-ua-esm-status 91-release-upgrade 95-hwe-eol; do
	if [[ -f /etc/update-motd.d/$script ]]; then
		chmod -x "/etc/update-motd.d/$script"
	fi
done
rm -rf /var/lib/update-notifier/updates-available /var/lib/landscape/landscape-sysinfo.cache /run/motd.dynamic

systemctl enable docker.service kocto-clab.service kocto-clab-watch.path \
	kocto-growroot.service kocto-ssh-keygen.service

step "Scheduling cleanup"
# cloud-finalの終了後に片付ける。片付けの途中でcloud-initが状態を書き戻さないようにするため。
cat >/run/systemd/system/kocto-build-finish.service <<'EOF'
[Unit]
After=cloud-final.service

[Service]
Type=oneshot
StandardOutput=tty
StandardError=tty
TTYPath=/dev/ttyS0
ExecStart=/bin/bash /run/kocto-seed/finish.sh
EOF
systemctl daemon-reload
systemctl start --no-block kocto-build-finish.service
