#!/bin/bash
# Ubuntu LTSのクラウドイメージを一度だけQEMUで起動し、Docker・containerlabと
# kocto のファイルを入れた問題VMのディスクを作る。ビルド用の起動の痕跡（machine-id、SSHの鍵、
# cloud-initの状態など）は消すので、問題VMの初回起動はまだ起動していないイメージと同じになる。
set -euo pipefail

SRC=${SRC:-/src}
CACHE=${CACHE:-/cache}
OUT=${OUT:-/out}
KOCTO_AUTOLOGIN=${KOCTO_AUTOLOGIN:-1}
# 作り替えの途中でaptが使う領域を含めた、出来上がるディスクの大きさ。CDIがPVCの大きさまで広げる。
DISK_SIZE=${DISK_SIZE:-6G}
TIMEOUT=${TIMEOUT:-5400}
LOG=${LOG:-$OUT/build-serial.log}
# shellcheck source=../versions.env
source "$SRC/versions.env"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

die() {
	echo "error: $*" >&2
	exit 1
}

fetch() {
	local url=$1 dest=$2
	if [[ ! -s $dest ]]; then
		echo "Downloading $url"
		curl -fsSL --retry 3 -o "$dest.part" "$url"
		mv "$dest.part" "$dest"
	fi
}

mkdir -p "$CACHE" "$OUT"

echo "Verifying Ubuntu cloud image $UBUNTU_SERIAL"
base=https://cloud-images.ubuntu.com/releases/$UBUNTU_CODENAME/release-$UBUNTU_SERIAL
image=$CACHE/ubuntu-$UBUNTU_SERIAL-$UBUNTU_IMAGE
sums=$CACHE/ubuntu-$UBUNTU_SERIAL-SHA256SUMS
fetch "$base/$UBUNTU_IMAGE" "$image"
fetch "$base/SHA256SUMS" "$sums"
fetch "$base/SHA256SUMS.gpg" "$sums.gpg"
export GNUPGHOME=$work/gnupg
mkdir -m 700 "$GNUPGHOME"
gpg --batch --quiet --import /usr/share/keyrings/ubuntu-cloudimage-keyring.gpg 2>/dev/null
status=$(gpg --batch --status-fd 1 --verify "$sums.gpg" "$sums" 2>/dev/null || true)
primary=$(awk '$2 == "VALIDSIG" { print $NF }' <<<"$status")
[[ $primary == "$UBUNTU_SIGNING_KEY_FINGERPRINT" ]] ||
	die "SHA256SUMS signature was not made by $UBUNTU_SIGNING_KEY_FINGERPRINT"
# 署名されたSHA256SUMSと、versions.envに固定した値の両方と照合する。
grep -q "^$UBUNTU_IMAGE_SHA256 \*$UBUNTU_IMAGE\$" "$sums" ||
	die "$UBUNTU_IMAGE_SHA256 is not listed for $UBUNTU_IMAGE in SHA256SUMS"
echo "$UBUNTU_IMAGE_SHA256  $image" | sha256sum --check --quiet -

echo "Verifying containerlab $CONTAINERLAB_VERSION"
tarball=$CACHE/containerlab_${CONTAINERLAB_VERSION}_linux_amd64.tar.gz
fetch "https://github.com/srl-labs/containerlab/releases/download/v$CONTAINERLAB_VERSION/containerlab_${CONTAINERLAB_VERSION}_linux_amd64.tar.gz" "$tarball"
echo "$CONTAINERLAB_SHA256  $tarball" | sha256sum --check --quiet -

echo "Preparing payload"
stage=$work/rootfs
cp -a "$SRC/rootfs" "$stage"
if [[ $KOCTO_AUTOLOGIN == 1 ]]; then
	cp -a "$SRC/autologin/." "$stage/"
fi
mkdir -p "$stage/opt/bin" "$stage/opt/kocto/lab"
tar -xzf "$tarball" -C "$stage/opt/bin" containerlab
chmod 0755 "$stage/opt/bin/containerlab"

seed=$work/seed
mkdir "$seed"
tar -C "$stage" --owner=0 --group=0 --numeric-owner -cf "$seed/payload.tar" .
cp "$SRC/build/provision.sh" "$SRC/build/finish.sh" "$SRC/versions.env" "$seed/"
printf 'instance-id: kocto-build\nlocal-hostname: localhost\n' >"$seed/meta-data"
cat >"$seed/user-data" <<'EOF'
#cloud-config
# 既定のubuntuユーザーは作らない。問題VMではcoreを使う。
users: []
package_update: false
package_upgrade: false
runcmd:
  - [sh, -c, 'mkdir -p /run/kocto-seed && mount -o ro LABEL=CIDATA /run/kocto-seed && bash /run/kocto-seed/provision.sh || { echo "KOCTO_BUILD FAILED" >/dev/ttyS0; systemctl poweroff; }']
EOF
truncate -s 128M "$work/seed.img"
mkfs.vfat -n CIDATA "$work/seed.img" >/dev/null
mcopy -i "$work/seed.img" "$seed"/* ::

echo "Provisioning in QEMU"
disk=$work/disk.qcow2
qemu-img convert -f qcow2 -O qcow2 "$image" "$disk"
qemu-img resize -q "$disk" "$DISK_SIZE"
qemu_args=(
	-machine q35 -smp 2 -m 2048 -display none -serial stdio
	-drive "if=virtio,file=$disk,format=qcow2,discard=unmap"
	-drive "if=virtio,file=$work/seed.img,format=raw,readonly=on"
	-nic "user,model=virtio-net-pci"
)
if [[ -w /dev/kvm ]]; then
	qemu_args+=(-accel kvm -cpu host)
else
	qemu_args+=(-accel "tcg,thread=multi,tb-size=256" -cpu max)
fi
timeout "$TIMEOUT" qemu-system-x86_64 "${qemu_args[@]}" </dev/null |
	tee "$LOG" | grep --line-buffered -a 'KOCTO_BUILD' || true
grep -a -q 'KOCTO_BUILD OK' "$LOG" || die "provisioning failed, see $LOG"

echo "Compressing image"
out=$OUT/ubuntu-clab.qcow2
qemu-img convert -c -f qcow2 -O qcow2 "$disk" "$out.part"
mv "$out.part" "$out"
{
	echo "UBUNTU_CODENAME=$UBUNTU_CODENAME"
	echo "UBUNTU_SERIAL=$UBUNTU_SERIAL"
	echo "UBUNTU_KERNEL=$UBUNTU_KERNEL"
	echo "DOCKER_VERSION=$DOCKER_VERSION"
	echo "CONTAINERLAB_VERSION=$CONTAINERLAB_VERSION"
	echo "KOCTO_AUTOLOGIN=$KOCTO_AUTOLOGIN"
	echo "SHA256=$(sha256sum "$out" | cut -d' ' -f1)"
} >"$OUT/build-info.env"
cat "$OUT/build-info.env"
