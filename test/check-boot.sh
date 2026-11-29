#!/bin/bash
# shellcheck disable=SC2154 # failedなどはrun-qemu.shが前に連結するtest/lib.shで定義される。
# userdataもNICもないVMが、ネットワーク待ちで遅れずにrunningまで起動することを確かめる。
state=$(systemctl is-system-running --wait)
report "INFO state=$state units $(systemctl is-active kocto-clab.service kocto-clab-watch.path | tr '\n' ' ')"
check boot-running test "$state" = running
check boot-units systemctl is-active --quiet kocto-clab.service kocto-clab-watch.path
root=$(findmnt --noheadings --output SOURCE /)
report "INFO kernel=$(uname -r) disk=$(lsblk --noheadings --nodeps --bytes --output SIZE "/dev/$(lsblk --noheadings --nodeps --output PKNAME "$root")") root=$(df --block-size=1 --output=size / | tail -n 1)"
# kocto-growrootがルートをディスクの終わりまで広げる。ディスクとの差は/bootなどの分。
check boot-growroot sh -c "[ \$(( \$(lsblk -bdno SIZE /dev/\$(lsblk -dno PKNAME $root)) - \$(df -B1 --output=size / | tail -n 1) )) -lt 2147483648 ]"
[[ $failed -eq 0 ]] || systemctl --failed --no-pager
finish
