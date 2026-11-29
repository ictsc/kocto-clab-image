# kocto-clab-image

ictsc-kocto の問題VMに使う、containerlab入りのKubeVirt containerDiskを作る。ベースはUbuntu 26.04 LTSのクラウドイメージで、VM内の `/opt/kocto/lab/topology.clab.yml` にトポロジーを置くと、containerlab が自動でdeployする。

カーネルは標準の7.0系で、全モジュールが1つのパッケージに入っている。clabのノード（コンテナ）の中から、SRv6（seg6、seg6local）、MPTCP、L2TP、XFRM interface、team、HSR、batman-adv、ksmbd、TIPC、tcのqdisc（CAKE、taprioなど）、nftの拡張（synproxyなど）、F2FSを使える。`make test-features` で確かめられる。

## 動作

| 契機 | 動作 |
| --- | --- |
| トポロジーの作成・変更 | 差分を適用する。変更していないノードは作り直さない |
| トポロジーの削除 | そのファイルからdeployしたlabを `destroy` する |
| VMの再起動 | ノードをそのまま起動し直し、リンクと `exec` を戻す。ノード内の設定やファイルは残る |

- トポロジー以外のファイル（startup-configやbind対象）を変えただけでは再deployしない。`touch /opt/kocto/lab/topology.clab.yml` で再実行する。
- ログは `journalctl -u kocto-clab -u kocto-clab-reload -u kocto-bundle` で確認できる。
- 問題VMにはNICもuserdataもない。ttyS0で `core` が自動ログインするので、`virtctl console` から入る。`core` はパスワードなしで `sudo` できる。
- `containerlab` と `clab` は `/usr/local/bin` にもリンクを置いているので、そのままコマンドとして使える。

## bundleディスク

問題VMにはネットワークがなく、VMの中でイメージをpullできない。トポロジー、関連ファイル、コンテナイメージをbundleディスクにまとめ、2本目のディスクとして付ける。ictsc-kocto はProblemの `spec.source` からこのリポジトリの `build/build-bundle.sh` でbundleを作り、VMに付ける。手元では次のように作れる。

```sh
make bundle LAB=path/to/problem   # out/bundle.qcow2 を作る
```

- `LAB` には `topology.clab.yml` と関連ファイルを置く。ノードの `image:` は明示する（kindの既定イメージはbundleに入らない）。
- bundleはラベル `KOCTO-BUNDLE` のext4で、`images/*.tar` と `lab/` を持つ。VMはこのディスクを見つけると、イメージを `docker load` し、`lab/` を `/opt/kocto/lab/` に置く。最後にトポロジーを置くので、そのままdeployされる。
- 同じ内容のbundleは二度適用しない。cloneしたVMや再起動後に、VM内で変えたファイルを上書きしないため。

## Problemでの使い方

```yaml
spec:
  machine:
    cpu: 2
    memory: 4Gi
    disk: 14Gi
    image:
      containerDisk: ghcr.io/ictsc/kocto-clab-image:<commit SHA>
```

- `machine.disk` は `14Gi` 以上にする。ictsc-kocto もbundleを使うProblemではこれを検査する。
- Docker用に使える領域は「ディスクの大きさ − 約3GiB」（14GiBで約11GiB）なので、使うイメージの展開後の合計に余裕を足して決める。
- 起動直後のメモリの使用量は約350MiB。

## ビルドと試験

Dockerがあればビルドできる。変更したら手元で試験を回してからmainに入れる。KVMがない環境（macOSなど）ではTCGで動くため、ビルドは20分ほど、試験は1回に10分以上かかる。

```sh
make disk              # out/ubuntu-clab.qcow2 を作る
make test              # 配置・変更・削除・再作成・再起動を確かめる
make test-no-userdata  # userdataもNICもなしで、14Gに広げたディスクで起動できることを確かめる
make test-bundle       # bundleだけでdeployできることを確かめる
make test-features     # SRv6（H.Encaps、End.DX4）、L2TPv3などがノードの中で動くことを確かめる
make container-disk    # ローカルにcontainerDiskイメージを作る（pushしない）
```

- `make test` では、確認スクリプトをcloud-initのNoCloudで渡し、NICを付けて起動する。ほかの試験では、問題VMと同じくuserdataもNICもなしで起動し、確認スクリプトを自動ログインしたシェルへ送る。
- `KOCTO_AUTOLOGIN=0` を付けてビルドすると、ttyS0の自動ログインが入らない。

### 作り方

`versions.env` で固定したクラウドイメージとcontainerlabを署名・sha256で検証し、クラウドイメージをQEMUで一度だけ起動して作り替える（`build/provision.sh`）。追加で入れるdocker.ioは、snapshot.ubuntu.comから `versions.env` で決めた時点のものを取る。

- カーネルはクラウドイメージに入っているものをそのまま使い、バージョンが `versions.env` と違えばビルドを止める。
- 自動更新（unattended-upgrades、snapd、aptのタイマー）は外す。カーネル、docker.io、containerd、runcはholdするので、作問中に `apt upgrade` しても変わらない。
- 最後に、ビルド用の起動の痕跡（machine-id、SSHのホスト鍵、cloud-initの状態、Dockerのengine-id、ログ）を消す（`build/finish.sh`）。これで問題VMは一度も起動していないイメージと同じ状態から初回起動する。
- cloud-initはKubeVirtのcloudInitNoCloudかcloudInitConfigDriveを付けたときだけ動く。userdataがなければ待たずに止まる。
- userdataのない問題VMではcloud-initが動かないので、その代わりを `rootfs/` に置く。ルートの拡張は `kocto-growroot.service`、SSHのホスト鍵の生成は `kocto-ssh-keygen.service`、NICを付けたときのDHCPは `90-kocto-dhcp.network` が受け持つ。

## 公開

GitHub Actionsは、pull requestではビルドだけを行い、`main` へのpushではビルドしたイメージを `ghcr.io/ictsc/kocto-clab-image:<commit SHA>` としてpushする。試験はActionsの画面から手動で実行して `test` を選んだときだけ回る。

## 更新

`versions.env` を書き換える。

- クラウドイメージ: 日付とsha256。カーネルのバージョンはイメージの `.manifest` にあるので、変わっていれば `UBUNTU_KERNEL` も直す。
- docker.io: snapshotの時点とバージョン。
- containerlab: バージョンとsha256。sha256はリリースの `checksums.txt` にある。

## 旧版（Flatcar）

以前はFlatcar Container Linux 4757.2.1をベースにしていた。FlatcarのカーネルにはSRv6、MPTCP、L2TPなどがなく、SRv6とMPTCPはFlatcarを自前でビルドしないと入らないため、Ubuntuに移した。

- 最後のFlatcar版はタグ `flatcar-final` のコミットにある。`git checkout flatcar-final` のあと `make disk` で同じものを作れる。
- 公開済みのFlatcar版のイメージは `ghcr.io/ictsc/kocto-clab-image:001a91ea318d239e5f83d2764ebee0e9c90708ab` にある。bundleの取り決めは同じなので、どちらのイメージでも同じbundleを使える。
