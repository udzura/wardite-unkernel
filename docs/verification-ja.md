# unkernel を Wardite で起動する

## spin からホストを利用する

0.4.1 は [Spinel 2fd3bb6c2](https://github.com/matz/spinel/tree/2fd3bb6c2de760604359e48ec71d78b7be4b95f2) で検証した。アプリケーションの `spin.toml` で Git タグを指定する。

```toml
[dependencies]
wardite-unkernel = { git = "https://github.com/udzura/wardite-unkernel.git", ref = "v0.4.1" }
```

`require "wardite-unkernel"` で [Wardite::Unkernel::Host](../lib/wardite/unkernel/host.rb) をロードする。読み込み時には起動しない。`Host.new` でゲストごとにホストを作り、`boot(wasm_path)` で終了コードを受け取れる。Alpine は `alpine_path:`、プロンプトに送る初期入力は `input:` で指定する。[組み込み用の最小例](../README.md#use-the-host-from-a-spin-package) と `./script/test-embed` を参照。

従来の [host.rb](../host.rb) は CLI の引数と動作確認用の入力を担当する。別プロセスから操作する場合は `Wardite::Unkernel.boot` の `host_command:` で独自ビルドの実行ファイルと引数を指定し、`console_io:` でシリアルコンソールを接続できる。

## 拡張ホストでの検証

単体ビルドは [Wardite `0e1bb27`](https://github.com/udzura/wardite/commit/0e1bb2747733450e75c115a02ae26d66fb14913b) に固定している。開発版の `spin.toml` は `memory_stats` と `linked_memory_stats` を利用できるよう、一時的に Wardite の `main` を参照する。

カーネルの import と起動用セクションはロード時に取得する。オプション指定時は、CRuby のプロセスが専用のパイプで VM と通信する。各機能の使い方と追加の依存は [README](../README.md#keep-guest-files) を参照。

| 再現コマンド | Spinel 版で確認した内容 |
|---|---|
| `./script/test-jit` | `kwemu_jit: true` でシェルのループを実行し、生成 Wasm の登録件数、失敗件数と電源断を確認 |
| `./script/test-data` | 2 MiB と末尾の目印を kwdata に書き、電源断と再起動を挟んで長さと末尾を確認 |
| `./script/test-snapshot` | 実行中の Alpine を保存し、元の VM を動かしたまま2台に復元。起動 ID とメモリの復元、ディスクの独立性、読み取り専用の 9P 共有、復元後の再保存を確認 |
| `./script/test-exec` | Alpine でユーザー権限のコマンド実行、連番と乱数のバイト列を各 307,200 バイト往復、標準エラー、終了コード 7 |
| `./script/test-share` | 9P2000.L の読み取り専用マウント、新規ファイルの参照、書き込みとシンボリックリンクの拒否 |
| `./script/test-net` | DHCP、DNS 設定、テスト用にホストのループバックを許可した HTTP の往復 |
| `./script/test-display` | SDL のダミードライバーで 640×480 の表示パターン、mmap、キーの押下と解放 |

ディスクの完了、受信フレーム、入力イベントは VM 側でキューに入れ、`wasm_host_irqs` の該当ビットを立てる。単一 CPU での確認で、物理ディスプレイや実キーボードを使った操作は未確認。

### コマンド実行と起動のタイミング

ログインシェルの起動中にコマンドを実行すると、終了コードが正しくても標準出力の末尾が欠けることがあった。[kwtty](https://github.com/pithings/unkernel/blob/8c60aa603a3e57e385b2abc7217702faf9a6cf81/guest/src/kwtty.c#L1395-L1426) は子プロセスの終了後、出力の転送が 50 ms 進まないと読み取りを打ち切る。そこで最初のプロンプトを待ち、kwtty の `OPENED` を受けてから標準入力を 4 KiB 以下に区切って送る。標準出力・標準エラー・終了状態はそれぞれ vsock から取得する。ゲストの時計とタイムアウトは変更していない。

### TCP の処理をどこで行うか

Alpine で `wget` を実行すると、ゲストの Linux がソケットを管理し、TCP の送受信を処理する。[kwnet](https://github.com/pithings/unkernel/blob/8c60aa603a3e57e385b2abc7217702faf9a6cf81/kernel/patches/linux/wasm-kwnet-an-Ethernet-device-backed-by-the-JavaScri.patch#L6-L17) は仮想 NIC で、ゲストとホストの間では Ethernet フレームを受け渡す。

[公式の JavaScript ホスト](https://github.com/pithings/unkernel/blob/8c60aa603a3e57e385b2abc7217702faf9a6cf81/js/core/net.ts#L3-L18) はゲストからの TCP 接続を終端し、外部への接続をバックエンドに渡す。ここでは [libslirp を使うヘルパー](../native/kwnet.c) がゲスト側の接続を終端し、ホスト OS のソケットで接続先と通信する。[Ruby 側](../lib/wardite/unkernel/kwnet.rb) は kwnet から任された TCP セグメントの分割とチェックサム計算を行う。ホストからゲストにコマンドを送る `--exec` は vsock を使うので、ネットワークを無効にしたまま利用できる。

### kwemu JIT

`./run alpine --kwemu-jit --measure` ではゲストの kwemu が頻出する AArch64 命令列を Wasm に変換する。ホストはメモリと関数テーブルを共有してコンパイルを完了し、関数を差し替える。解放時には元の関数に戻す。生成と呼び出しのコストがあるため既定では無効にしている。Wardite 自身の MIR JIT も無効のまま。

### デスクトップのポインタ

Alpine の Xorg がマウスとタブレットの両方を開く場合、既定では絶対座標を送る。連続する移動は最大毎秒60回にまとめ、クリックの前には最新の位置を送る。ゲームで相対移動を使う場合は `--pointer relative`、glimmer で両デバイスを確認する場合は `--pointer both` を指定する。

ホスト側の矢印を使うには、Xorg をインストールした Alpine ディスクで次のように起動してから、ゲストでデスクトップを起動する。

```sh
./run alpine --display --data /path/to/kwdata.ext4 --xkb-cache --host-cursor --console
```

`--host-cursor` はゲスト内で起動中だけ Xorg に `-nocursor` を付け、SDL の標準ポインタをそのまま使う。ポインタの表示はゲストの描画を待たない。クリックの処理やウィンドウ移動はゲスト側で行う。文字選択やリサイズ時に形状を切り替えたい場合は、このオプションを外す。

停止中のデータディスクに対して `./script/test-host-cursor /path/to/kwdata.ext4` を実行すると、複製を使って Xorg の引数と、再起動後に本来の実行ファイルに戻ることを確認できる。

### XKB コンパイル結果の再利用

Xorg は起動時に、キーボード配列や修飾キーなどの設定を `xkbcomp` に渡して、バイナリ形式のキーマップ（`.xkm`）を作る。
`--xkb-cache` はこの処理をゲスト内で省くためのオプション。Xorg、xkbcomp、xkeyboard-config を導入済みの Alpine データディスクを指定する。

```sh
./run alpine --display --data /path/to/kwdata.ext4 --xkb-cache --console
```

ホストが有効化を通知したら、通常どおりデスクトップを起動する。ゲストの root 権限で一時的に bind mount し、Xorg が `:0` 用に呼び出す形式だけを対象にする。パッケージの更新時にはこのオプションを外して起動する。

- キーマップの入力と引数、コンパイラと APK 管理情報、XKB 設定ツリーのパス・サイズ・更新時刻・変更時刻を照合する。変更があれば作り直す。
- 成功した結果はゲスト内の `/var/cache/wardite-xkb` に保存する。起動ごとの利用状況は `/run/wardite-xkb/events` で確認できる。
- `./script/test-xkb-cache /path/to/kwdata.ext4` は複製したディスクで、同一入力の出力一致、配列変更、設定更新、失敗時の動作を検証する。

macOS arm64、Spinel、SDL ダミードライバーで Alpine の Xorg を起動すると、初回は2件とも `miss`、同一ディスクの再起動後は2件とも `hit` だった。初回には照合のコストが加わる。再利用で短縮できるのはキーマップ作成の時間で、起動後の描画速度には影響しない。

## 初回の検証記録（Wardite 1.4.1）

以下の手順と数値は拡張前の記録。

macOS arm64 で、配布版の `unkernel.wasm` から **BusyBox と Alpine Linux 3.24.4 のシェルが起動した**。どちらもゲストで `uname -srm` が `Linux 7.3.8+ aarch64` を返し、電源断後に終了コード 0 を確認した。Alpine では `id` が `uid=1000(user)` を返した。自動試験に加え、Alpine では端末からの手入力も確認した。

[Wardite v1.4.1](https://github.com/udzura/wardite/releases/tag/v1.4.1)（`00e126f`）のライブラリを [host.rb](../host.rb) と共に、リポジトリ指定の [Spinel a6454297](https://github.com/matz/spinel/commit/a6454297079f25e7d1d4d0d094ffdd45b3d9ac0b) でネイティブ実行ファイル `build/wardite-unkernel` にコンパイルした。Wardite 本体とゲストのバイナリは無変更。既定の Spinel 版は起動時に Node.js も CRuby も使わない。配布版の `wardite` コマンド単体ではホストが不足してリンクに失敗する。

## 再現手順

Apple Silicon の macOS で、このリポジトリのルートから実行する。既定の Spinel 版には Xcode Command Line Tools を使う。Wardite 本体のチェックアウトやグローバルな gem のインストールは不要。

```sh
./run base
./run alpine
```

`run` は [unkernel v0.3.0-261211-8c60aa6](https://github.com/pithings/unkernel/releases/tag/v0.3.0-261211-8c60aa6) のカーネルと、Alpine の場合は `alpine.erofs` を使用する。不足しているファイルは公式リリースから取得し、毎回 SHA-256 を検証する。npm の同バージョンに入っている `dist/unkernel.wasm` と公式リリース版はバイト単位で同一。`unkernel.names` はこのバージョンが要求する `unkernel` モジュールの関数名一覧。

ゲストのプロンプトを検知すると自動入力が始まる。`uname` の結果、Alpine なら `3.24.4` と `uid=1000(user)`、独立した行の `SPINEL-PROBE-OK`、`reboot: Power down` と最後の `[host] exit=0` を確認する。[BusyBox のログ](results/base.log) と [Alpine のログ](results/alpine.log) に実行例がある。切り替え回数などは試行ごとに変わる。

### CRuby と YJIT

`--runtime cruby` は通常の CRuby、`--runtime yjit` は同じ CRuby に `--yjit` を付けて起動する。どちらも PATH 上の `ruby` とローカルに展開した Wardite 1.4.1 を使い、Spinel は取得しない。検証には CRuby 4.0.9 を使った。YJIT を指定しても実際に有効にならない場合はエラーで終了する。

```sh
./run --runtime cruby alpine --console
./run --runtime yjit base --console
```

`--console` を外すと自動入力で試せる。`--measure` を指定すると、準備完了後に新しいプロセスを起動し、各段階の経過秒を記録する。ゲストの終了後、検査に合格した試行を `build/timings.jsonl` に追記する。

```sh
./run --runtime cruby alpine --measure
./run --runtime spinel alpine --measure
./run --runtime yjit alpine --measure
```

Apple M3 Pro での初回の実測では、プロンプトまで CRuby で 240.55 秒、YJIT 有効時は 155.75 秒、Spinel で 9.61 秒だった。各条件 1 回の[生データ](results/alpine-timings.jsonl)と[測定条件・再現手順](../README.md#alpine-boot-times)を参照。

### 対話確認

```sh
./run alpine --console
```

Alpine のプロンプトが出たら、**ゲストのシェル内**で次を実行する。最後のコマンドでゲストが終了する。

```sh
uname -srm
cat /etc/alpine-release
id
sudo poweroff -f
```

`./run base --console` の場合はゲストの root として起動する。終了にはゲストで `poweroff -f` を使う。対話モードはホストの端末設定を一時変更し、終了時に戻す。入力のリダイレクトも可能。標準入力の EOF だけではゲストを終了しない。

### ビルドと自動判定

Spinel 版の初回は `./run` が [build.sh](../build.sh) を呼ぶ。Wardite 1.4.1、Spinel とパーサーのソースを `build/` に取得し、コンパイラとホストを並列数 2 でビルドする。コンパイル時の一部のインライン RBS に関する警告は `build/compile.log` に残る。ホストを再ビルドするには `./build.sh` を使う。

`./script/test` は Ruby から両方のゲストを起動する。各 600 秒のタイムアウトを設け、カーネル情報、シェルでのコマンド実行結果、電源断、終了コード、ブロック読み取りの有無を検査する。既定の Spinel 版は `build/base.log`、`build/alpine.log` に出力する。`./script/test cruby` と `./script/test yjit` はそれぞれの実行方式で両ゲストを検査し、ログ名の先頭に `cruby-` または `yjit-` を付ける。

## 標準 CLI で何が足りないか

[公式バイナリでの実行記録](results/cli.log) に各ファイルの SHA-256 と終了コードを記録した。ここでは [Wardite のリリース](https://github.com/udzura/wardite/releases/tag/v1.4.1) から `wardite-v1.4.1-aarch64-macos.13.0.gz` を取得して `build/wardite` に展開し、実行権限を付けたものを使う。`./run base` で取得済みのカーネルを渡す。

```sh
./build/wardite build/unkernel.wasm
./build/wardite --no-wasi --invoke _start build/unkernel.wasm
```

`unkernel.wasm` と `unkernel-up.wasm` はいずれも `module unkernel not found (NameError)` で終了する。`--compile-wmir` では仮の import で 15,849 個の定義関数を変換できる。変換後のファイルも実行時は実ホストのリンクが必要。`unkernel-smp.wasm` はそれより前に共有メモリの読み込みで止まる。3 ファイルとも `wasm-tools validate` は成功した。

| 必要な処理 | 標準 CLI の状態と検証用ホストの対応 |
|---|---|
| インスタンス化 | [CLI](https://github.com/udzura/wardite/blob/v1.4.1/lib/wardite/cli/cli.rb#L130) は任意の `import_object` を渡さない。ライブラリの [HashModule とメモリのリンク](https://github.com/udzura/wardite/blob/v1.4.1/lib/wardite.rb#L461) を使って `env.memory`、`unkernel`、`wasi_snapshot_preview1` を渡す。専用の WASI が[既定の実装](https://github.com/udzura/wardite/blob/v1.4.1/lib/wardite/load.rb#L645)で上書きされないよう `enable_wasi: false` を指定する。 |
| メモリと起動データ | UP は Wasm32 の非共有メモリを要求する。宣言は最小 175、最大 65,536 ページ。ゲスト用に 2,048 ページ（128 MiB）を固定で提供。`--memsize` はリンク後に grow するので import を満たせない。[標準ローダー](https://github.com/udzura/wardite/blob/v1.4.1/lib/wardite/load.rb#L1444) はカスタムセクションを読み飛ばすため、ホスト側で `unkernel.cmdline` を argv に、`unkernel.initrd` を仮想のプリオープンディレクトリ内の `initrd` として渡す。 |
| タスク切り替え | [公式ホスト](https://github.com/pithings/unkernel/blob/8c60aa603a3e57e385b2abc7217702faf9a6cf81/js/core/kernel.ts#L1267-L1293) は JSPI を使う。検証用ホストは [Ruby の Fiber](../host.rb#L41) で同一インスタンスの `_start` と `ret_from_fork(prev, next)` を実行する。`wasm_switch_to` で中断し、既存タスクなら保存した Fiber を再開、新規なら Fiber を作成する。終了したタスクは再開しない。復帰値は自分に切り替えたタスクのポインタ。 |
| WASI Preview 1 | カーネルは 13 関数を使用。[標準 WASI](https://github.com/udzura/wardite/blob/v1.4.1/lib/wardite/wasi.rb#L64) には `sched_yield` がなく、`poll_oneoff` は [ENOSYS](https://github.com/udzura/wardite/blob/v1.4.1/lib/wardite/wasi.rb#L255)（52）を返す。前者はこの同期構成で成功を返し、後者は標準入力と相対タイマーを処理する。入力なしの `fd_read` は AGAIN。時刻・乱数・argv・出力に既存の Wardite 実装を利用。終了は `proc_exit` の値を返す。[公式 WASI](https://github.com/pithings/unkernel/blob/8c60aa603a3e57e385b2abc7217702faf9a6cf81/js/core/wasi.ts#L488-L537) と異なり、汎用の非同期イベントループは持たない。 |
| デバイスと JIT | UP の `unkernel` 関数は 70 個。内訳はドライバ 64 個、タスク切り替え・スナップショット・スタックトレース各 1 個、kwemu JIT 3 個。未接続のデバイスは個別の probe 規約に従って不在とし、使わない関数は呼ばれたらエラーにする。`kw_host_jit_caps` は 0 を返してゲスト CPU の JIT を無効化。Wardite の MIR JIT もオフ。 |
| Alpine のルート FS | [kwblk](https://github.com/pithings/unkernel/blob/8c60aa603a3e57e385b2abc7217702faf9a6cf81/js/core/block.ts#L291-L372) に従い `block_info`、`block_submit`、`block_reap` を提供し、読み取り専用のイメージを `/dev/wda` として接続する。読み取りはすべて同期完了。BusyBox のみなら不要。ホストディレクトリのマウントや永続化はしない。 |

[全関数のシグネチャ一覧](results/imports.tsv) には比較用に Node.js 26.12.1 の公式ホストで観測した呼び出し回数も収録した。これは Spinel の回数とは別の記録。[BusyBox](results/node-base.json) で 28 種類、[Alpine](results/node-alpine.json) で 29 種類の関数が実際に呼ばれた。メモリの import は表の外に 1 個ある。呼び出されない関数にもリンク時の登録は必要になる。

### 不足機能の個別再現

```sh
bin=./build/wardite
for name in sched_yield poll_oneoff importmem; do
  wasm-tools parse "probes/$name.wat" -o "build/$name.wasm"
  "$bin" --invoke probe "build/$name.wasm"
done
```

順に `unknown WASI import sched_yield`、`I32(52)`、`unknown import` となる。`poll_oneoff` の 52 はゲストへの errno で、プロセスの終了コードは 0。

### Node.js 版との比較

[probes/trace.cjs](../probes/trace.cjs) は公式 SDK のホスト呼び出しを記録する。比較に使った Node.js は 26.12.1。リポジトリのルートで `./run alpine` を一度実行してから、次の手順で追試できる。`build/trace.json` に結果が保存される。

```sh
mkdir -p build/reference
(
  cd build/reference
  npm pack --ignore-scripts unkernel@0.3.0-261211-8c60aa6
  tar -xzf unkernel-0.3.0-261211-8c60aa6.tgz
)
cmp build/unkernel.wasm build/reference/package/dist/unkernel.wasm
node --require ./probes/trace.cjs build/reference/package/dist/cli.mjs \
  --kernel ./build/unkernel.wasm --distro ./build/alpine.erofs \
  --cpus 1 --mem 128 --no-net --no-jit --no-vsock --stats --timeout 15 \
  --input '{2}uname -srm\n{1}cat /etc/alpine-release\n{1}id\n{1}sudo poweroff -f\n'
```

[results/](results/) は初回の検証記録。端末ログから表示制御コードを除去し、改行を LF に統一した。両ホストで入力のタイミングが異なるため、この記録から速度を比較することはできない。

## 対応範囲を広げる場合

- **単一 CPU の配布 CLI 対応**には、上記のホストを選択できる入口が要る。専用の実行ファイルとして分けてもよい。VM の命令追加なしに今回の範囲は動いた。長時間運用ではタスク終了時の Fiber 解放、[VM のフレーム管理](https://github.com/udzura/wardite/blob/v1.4.1/lib/wardite/efflorescence/vm.rb#L713-L744) とプロファイル、各種異常終了を検証する必要がある。今回の試験は短時間のシェル操作に限る。
- **SMP** は最小 185 ページの shared memory32 を要求する。[共有メモリの読み込み](https://github.com/udzura/wardite/blob/v1.4.1/lib/wardite/load.rb#L920)、共有ストレージ、[実バイナリに含まれる 40 種のアトミック命令](results/smp-atomics.txt)（load/store、RMW、比較交換、wait32/notify）、CPU ごとのインスタンスとタスク管理、CPU 間割り込み・同期が必要。追加の import は `wasm_init_flag`、`wasm_cpu_count`、`wasm_cpu_start`、`wasm_stack_drop`。`kw_secondary_entry` 等の呼び出しもホストが担う。バンドルから自動選択するなら `unkernel.kernel.smp.kwpatch` の適用も要る。配布の UP と SMP はともに memory32。
- **オプション機能**には別途ホスト実装が必要。ネットワーク、永続ディスク、画面・音声、入力、vsock、共有メモリデバイス、USB 等は未接続。非同期デバイスには完了通知・割り込み・待機解除が要る。[kwemu JIT](https://github.com/pithings/unkernel/blob/8c60aa603a3e57e385b2abc7217702faf9a6cf81/js/core/jit.ts#L6-L38) には生成 Wasm の動的ロードとメモリ・テーブル共有、関数スロットの差し替え・復元が必要。スナップショットにはタスクの停止と `wasm_snapshot_point`、`kw_resume` 等の協調が要る。
- **対象リビジョン**はリリースの `8c60aa6`。調査時の [main 580e63d](https://github.com/pithings/unkernel/blob/580e63d925668f3bd7c76a6a65b7dadba471d7f6/js/core/kernel.ts#L1297-L1298) は `wasm_sync_begin` と `wasm_sync_end` を追加している。main のカーネル再ビルドと起動は未検証。
