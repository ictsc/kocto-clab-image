#!/bin/bash
# shellcheck disable=SC2154 # failedなどはrun-qemu.shが前に連結するtest/lib.shで定義される。
# 作問で使うカーネルの機能を、clabのノード（コンテナ）の中から使えるかを確かめる。
# トポロジーはtest/features-lab。SRv6の経路はトポロジーのexecで、L2TPv3などはここで設定する。
report "INFO kernel=$(uname -r)"
expect_nodes features-nodes 4

node() {
	local name=$1
	shift
	docker exec "clab-kocto-features-$name" "$@"
}

# SRv6: r1-r2間はIPv6しかないので、IPv4のpingが通ればSRv6で運ばれている。
check srv6-encap-route sh -c 'docker exec clab-kocto-features-r1 ip route show 10.2.0.0/24 | grep -q "encap seg6 mode encap"'
check srv6-end-dx4-route sh -c 'docker exec clab-kocto-features-r2 ip -6 route show fc00:2::d4 | grep -q "End.DX4"'
check srv6-ping node h1 ping -c 3 -W 2 10.2.0.2
report "INFO srv6 r2 $(node r2 ip -s -6 route show fc00:2::d4 2>&1 | tr -s ' \n' ' ')"
check srv6-end-dx4-counted sh -c '[ "$(docker exec clab-kocto-features-r2 ip -s -6 route show fc00:2::d4 | sed -n "s/.*packets \([0-9]*\).*/\1/p")" -gt 0 ]'

# L2TPv3: UDPとIPの両方のカプセル化で、l2tpethのL2の上にIPv4を通す。
l2tp_pair() {
	local encap=$1 tid=$2 sid=$3 net=$4 ports=()
	[[ $encap == udp ]] && ports=(udp_sport 1701 udp_dport 1701)
	node r1 ip l2tp add tunnel tunnel_id "$tid" peer_tunnel_id "$((tid + 1))" encap "$encap" local 192.0.2.1 remote 192.0.2.2 "${ports[@]}" &&
		node r2 ip l2tp add tunnel tunnel_id "$((tid + 1))" peer_tunnel_id "$tid" encap "$encap" local 192.0.2.2 remote 192.0.2.1 "${ports[@]}" &&
		node r1 ip l2tp add session name "l2tp$encap" tunnel_id "$tid" session_id "$sid" peer_session_id "$((sid + 1))" &&
		node r2 ip l2tp add session name "l2tp$encap" tunnel_id "$((tid + 1))" session_id "$((sid + 1))" peer_session_id "$sid" &&
		node r1 ip addr add "$net.1/24" dev "l2tp$encap" && node r1 ip link set "l2tp$encap" up &&
		node r2 ip addr add "$net.2/24" dev "l2tp$encap" && node r2 ip link set "l2tp$encap" up
}
check l2tpv3-udp-setup l2tp_pair udp 10 100 172.16.1
check l2tpv3-udp-ping node r1 ping -c 3 -W 2 172.16.1.2
check l2tpv3-ip-setup l2tp_pair ip 20 200 172.16.2
check l2tpv3-ip-ping node r1 ping -c 3 -W 2 172.16.2.2
report "INFO l2tp r1 $(node r1 ip l2tp show session 2>&1 | tr -s ' \n' ' ')"

# そのほか、旧版のFlatcarになかった機能を、ノードの中から作れるか。
check mptcp-enabled sh -c '[ "$(docker exec clab-kocto-features-r1 sysctl -n net.mptcp.enabled)" = 1 ]'
check mptcp-endpoint node r1 ip mptcp endpoint add 192.0.2.1 dev eth3 signal
check xfrm-interface node r1 ip link add xfrm7 type xfrm dev eth3 if_id 7
check team node r1 ip link add team0 type team
check hsr sh -c 'docker exec clab-kocto-features-h1 sh -c "ip link add d1 type dummy && ip link add d2 type dummy && ip link add hsr0 type hsr slave1 d1 slave2 d2"'
check vrf node r1 ip link add blue type vrf table 100

# ノードからは自動で読み込まれないものは、VMで読み込めるかを見る。
for module in batman_adv mac80211_hwsim ksmbd tipc sch_cake sch_taprio nft_synproxy f2fs; do
	check "module-$module" modprobe "$module"
done
finish
