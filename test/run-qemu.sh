#!/bin/bash
# out/ubuntu-clab.qcow2（DISKで変えられる）をQEMUで起動してゲスト内でCHECKを実行し、「KOCTO_TEST RESULT ok」で合否を決める。
#
# 環境変数:
#   CHECK      実行する確認スクリプト（必須）
#   DELIVERY   cloud-init: cloud-initのNoCloudでunitとして置き、NICを付けて起動する。再起動をまたぐ確認に使う。
#              serial:     問題VMと同じくuserdataもNICもなしで起動し、自動ログインしたシェルへ送る。
#   DISK       起動するディスク（既定はout/ubuntu-clab.qcow2）
#   BUNDLE     2本目のディスクとして読み取り専用で付けるbundle
#   DISK_SIZE  ディスクを広げる大きさ（例: 14G）。空ならイメージの大きさのまま
#   MEMORY, TIMEOUT, LOG
set -euo pipefail

SRC=${SRC:-/src}
OUT=${OUT:-/out}
CHECK=${CHECK:?CHECK is required}
DELIVERY=${DELIVERY:-serial}
BUNDLE=${BUNDLE:-}
DISK=${DISK:-$OUT/ubuntu-clab.qcow2}
DISK_SIZE=${DISK_SIZE:-}
MEMORY=${MEMORY:-1400}
TIMEOUT=${TIMEOUT:-3600}
LOG=${LOG:-$OUT/test-serial.log}

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# 成果物を初回起動済みにしないよう、差分ディスクを重ねる。
# shellcheck disable=SC2086
qemu-img create -q -f qcow2 -F qcow2 -b "$DISK" "$work/disk.qcow2" $DISK_SIZE
cat "$SRC/test/lib.sh" "$CHECK" >"$work/check.sh"

qemu_args=(
	-machine q35 -smp 2 -m "$MEMORY" -display none -serial stdio
	-drive "if=virtio,file=$work/disk.qcow2,format=qcow2"
)
if [[ -w /dev/kvm ]]; then
	accel=kvm
	qemu_args+=(-accel kvm -cpu host)
else
	accel=tcg
	# TCGの変換キャッシュは既定で大きく、メモリの少ないDocker環境ではOOMで落ちるため絞る。
	qemu_args+=(-accel "tcg,thread=multi,tb-size=256" -cpu max)
fi
if [[ -n $BUNDLE ]]; then
	qemu_args+=(-drive "if=virtio,file=$BUNDLE,format=qcow2,readonly=on")
fi

console=/dev/null
case $DELIVERY in
cloud-init)
	mkdir "$work/seed"
	printf 'instance-id: kocto-test\n' >"$work/seed/meta-data"
	jq -n --rawfile script "$work/check.sh" '{
		write_files: [
			{path: "/opt/kocto-test/check.sh", permissions: "0755", content: $script},
			{path: "/etc/systemd/system/kocto-test.service", content: "[Unit]\nAfter=kocto-clab.service\n[Service]\nType=oneshot\nExecStart=/opt/kocto-test/check.sh\nStandardOutput=tty\nStandardError=tty\nTTYPath=/dev/ttyS0\n[Install]\nWantedBy=multi-user.target\n"}
		],
		runcmd: [["systemctl", "enable", "kocto-test.service"], ["systemctl", "start", "--no-block", "kocto-test.service"]]
	}' | { echo '#cloud-config'; cat; } >"$work/seed/user-data"
	truncate -s 4M "$work/seed.img"
	mkfs.vfat -n CIDATA "$work/seed.img" >/dev/null
	mcopy -i "$work/seed.img" "$work/seed/meta-data" "$work/seed/user-data" ::
	qemu_args+=(
		-drive "if=virtio,file=$work/seed.img,format=raw,readonly=on"
		-nic "user,model=virtio-net-pci"
	)
	;;
serial)
	qemu_args+=(-nic none)
	console=$work/console
	mkfifo "$console"
	: >"$LOG"
	# エコーされる入力はbase64なので、結果の行と混ざらない。
	(
		until grep -a -q '(automatic login)' "$LOG"; do sleep 2; done
		# シェルが入力を読み始める前に送ると、端末の行バッファ（4095文字）で切れる。
		# bashが入力を待つときに出すbracketed pasteの開始（ESC[?2004h）まで待つ。
		until grep -a -q $'\e\\[?2004h' "$LOG"; do sleep 2; done
		sleep 2
		echo "echo $(base64 -w0 "$work/check.sh") | base64 -d >/tmp/kocto-check.sh && sudo bash /tmp/kocto-check.sh"
		sleep infinity
	) >"$console" &
	;;
*)
	echo "error: unknown DELIVERY: $DELIVERY" >&2
	exit 2
	;;
esac

echo "Booting with accel=$accel, delivery=$DELIVERY, serial log: $LOG"
timeout "$TIMEOUT" qemu-system-x86_64 "${qemu_args[@]}" <"$console" |
	tee "$LOG" | grep --line-buffered KOCTO_TEST || true

grep -q 'KOCTO_TEST RESULT ok' "$LOG"
