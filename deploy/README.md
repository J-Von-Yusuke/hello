# 別の Ubuntu へ反映する手順

CacheLib **v20240621**(commit `c5c0d9b`)用のパッチです。`main` には当たりません。

## 1. 新しく入れる場合

```bash
scp -r deploy/ user@host:~/cachelib-ru-deploy
ssh user@host
cd ~/cachelib-ru-deploy && chmod +x install.sh && ./install.sh ~/cachelib-ru
```

clone → submodule(全履歴)→ パッチ適用 → `contrib/build.sh -j -T`(依存込み 30〜90 分)。

## 2. 既に v20240621 をビルド済みの場合

```bash
./install.sh --existing /path/to/CacheLib
```

パッチを当てて `cachebench` だけを再ビルドします(数分)。既に当たっていれば何もしません。HEAD が `c5c0d9b` でなければ止まります。

パッチは次の 10 本で、この順に当たります(2b、2c)。

| パッチ | 内容 |
|---|---|
| `cachelib-v20240621-ru-stats-ruogc.patch` | 本体(ru-stats に ru-otsu-ghost-cb-adm を足したもの。SR の二重回収の修正も入っています) |
| `cachelib-v20240621-fix-otsu-replay.patch` | piecewise- / block-replay の修正と、追加カウンタ(2b) |
| `cachelib-v20240621-proposed-config.patch` | 提案手法の設定を JSON の入れ子で書く(2c)、篩の既定を `fill=0` に |
| `cachelib-v20240621-reinsert-ii.patch` | 提案手法の再挿入(cb)を II 配置にも書けるように。II では新規挿入が書き直しを待たない |
| `cachelib-v20240621-user-logical.patch` | 再挿入を含まないユーザー分の logical 書込量(`navy_bc_user_logical_written`)と、それで止める `--byte_axis_user` |
| `cachelib-v20240621-shutdown-quiesce.patch` | 終了時の固まりの修正。BlockCache は破棄の前に回収スレッドを止める(回収中の再挿入が、先に破棄された allocator を使って永久に待つことがあった) |
| `cachelib-v20240621-ii-class-capacity.patch` | `ii_per_hint` で、クラス c の再挿入用の配置をクラス c の容量として数える(容量配分の下限と ghost gradient がクラス単位になる) |
| `cachelib-v20240621-reinsert-dropped.patch` | カウンタ `navy_bc_reinsert_dropped_bytes`。再挿入の方針が残すと判定したのに、書き直す先の空きがなく捨てたバイト数(動作は変えない) |
| `cachelib-v20240621-navythread-startup.patch` | 起動時にまれに固まる不具合の修正。回収スレッドの FiberManager を、そのスレッド自身が作る(CacheLib 本家の 6bf60dc8、issue 469 と同じ直し方) |
| `cachelib-v20240621-ruh-update-sr-only.patch` | RU Update を SuperRegion を使うときだけ出す。以前は、FDP を有効にすると base でも起動のたびに全ハンドルへ出していた(RU の大きさを測るため) |

**古い版が入っていても、手で外す必要はありません。** `install.sh` が、次を `git apply -R` で自動的に外してから当て直します。

- 旧パッチ `cachelib-v20240621-ru-stats.patch`
- 前回の `install.sh` が当てた版(この checkout の `.git/ruogc-applied/` に写しが残っています)。パッチの中身を更新して `install.sh` をもう一度実行しても、そのまま使えます
- 既に BigHash / SFIFO の Appendix パッチが入っていれば、一度外して、更新後にまた当てます(当たらなければ警告します)

一部だけ当たっている木(本体だけ、本体 + 修正だけ)には、足りない分だけを当てます。その木に自分で入れた変更があって、パッチが当たらないときは止まります。その変更を捨てて構わないなら `--force` を付けてください(`cachelib/` と `contrib/` の変更を捨てます。捨てるファイルは先に表示します)。パッチをすべて外して元(`c5c0d9b`)に戻すには:

```bash
./install.sh --revert /path/to/CacheLib      # 戻したあと、cachebench を作り直す
```

## 2b. Replay 修正パッチ(`piecewise-replay` / `block-replay` を使うとき必須)

`cachelib-v20240621-fix-otsu-replay.patch`(6 ファイル、約 9 KB)。本体パッチの上に当てます。**`install.sh` が自動で当てます**(`--existing` でも同じ)。BigHash / SFIFO パッチの前でも後でも当たります。

`install.sh` を使わず手で当てるときは、本体パッチの後にこれを当てて、cachebench を作り直してください。

```bash
git -C /path/to/CacheLib apply ~/cachelib-ru-deploy/cachelib-v20240621-fix-otsu-replay.patch
```

- **何が直るか**: `piecewise-replay` と `block-replay` は、GET が miss すると同じ要求番号のまま SET を出します。この SET の `isRep`(「この要素はオブジェクトの代表」)が false になるため、NVM に入った要素が全部「代表ではない」扱いになり、Otsu に admit が 1 件も届かず、τ が **いつまでも -1.0 のまま**でした(書込量は関係ありません)。最初のピース(または単一ピース)の SET も代表にし、`origSize` にピース分割前のオブジェクトサイズを入れます。`oracle-general-replay`、`replay`(KV)、`workload` は元から正しく、変わりません。
- **足すカウンタ**: `navy_bc_gs`、`navy_bc_ff_mean`(ghost_gradient のとき)、`navy_bc_otsu_{admits,recalcs,nosplits,adm_bins,req_bins,adm_bytes,req_bytes}`。τ が -1 のままのときは、`admits` が 0 なら admit が届いていない、`recalcs` が 0 なら admit が recalc(既定 100000)に足りない、`nosplits` が `recalcs` と同じなら分割する価値がない(サイズ階級が 1 つなど)、と読み分けられます。

## 2c. 提案手法の設定(`cache_config` の `"proposed"`)

`cachelib-v20240621-proposed-config.patch`(3 ファイル、約 10 KB)で、提案手法の設定を、役割ごとにまとめた JSON として書けます。これまでの `"k=v/k=v"` の文字列(`navyOtsuParams` など)は書かなくて済みます。値は数値・真偽値・文字列のままで、記入例は `proposed.example.json` です。

```json
"cache_config": {
  "proposed": {
    "superRegion": { "sizeMB": 1024, "clean": 2, "adopt": true },
    "classifier":  { "type": "otsu", "bins": 1, "recalc": 100000, "hold": 4, "band": 2 },
    "capacity":    { "policy": "ghost_gradient", "step": 0.02, "w": 0, "ghostFrac": 0.05 },
    "reinsertion": { "placement": "pi", "cb": { "lambda": 0, "base": "marg" } }
  }
}
```

**オプション**(書かなければ使いません): `"admission": { "min": 1, "ghost": 1, "fill": 0 }`(DRAM の篩)、`"bigHash": { "mode": "sr", "w": 0, "cb": true }`(BigHash。`navyBigHashSizePct > 0` が要ります)。

| グループ | 役割 | 書けるキー(展開先) |
|---|---|---|
| `superRegion` | SR(= RU)の大きさと回収 | `sizeMB`(navySuperRegionSizeMB)、`clean`(navyCleanSuperRegions。回収が常に空けておく SR の数。既定 1)、`adopt`(navyAdoptSR)、`ruhUpdate`(navyRuhUpdate)、`trimOnReclaim`(navyTrimOnReclaim)、`fromDevice`(navySuperRegionFromDevice) |
| `classifier` | サイズ分類 | `type`(navyPlacementClassifier。`otsu`)。ほかのキーは Otsu のパラメータ(navyOtsuParams): `bins` `recalc` `hold` `band` `no_split_pct` `minsmall` |
| `capacity` | クラスごとの容量配分 | `policy`(navyCapacityPolicy。`ghost_gradient` / `static`)、`floors`(navyPlacementCapacityFloors)、`ghostFrac`(navyGhostFrac)。ほかのキーは ghost_gradient のパラメータ(navyCapacityParams): `fc` `ff` `step` `ffmax` `w` `move` `win` |
| `reinsertion` | 再挿入 | `placement`(navyReinsertPlacement。`original` / `pi` / `ii` / `ii_per_hint`)、`cb`(navyReinsertionCb。`true` か、`lambda` `eps` `min` `max_frac` `decay` `max_size` `seed` `gfrac` `base` のオブジェクト) |
| `admission` | DRAM の篩(**オプション**。書かなければ使いません) | `min`(既定 1)、`ghost`(既定 **1** = そのエンジン(BlockCache / BigHash)の容量と同じバイト数だけ、断った物を覚える)、`fill`(既定 0)、`gens` `items`(nvmAdmissionDram)。`bigHash`(nvmAdmissionDramBigHash)に BigHash 用の `{ "gens": 4 }` など。BigHash 用を書かなければ、BlockCache と同じ値(Bloom は 4 世代)になります |
| `bigHash` | BigHash(Appendix) | `mode`(navyBigHashMode。`sr` のときのパラメータ `ff` `step` `w` `lambda` `hmin` `items` などは、この中に並べます)、`cb`(navyBigHashCb。`true` か `{ "items": N }`) |

- **書いたグループだけが有効になり、書かなければ無効**です。無効 = これまでの CacheLib と同じ動きです。グループは中身が空でも(`"admission": {}`)有効になり、書かなかったキーは既定値になります(`classifier` は `otsu`、`capacity` は `ghost_gradient`、`reinsertion` は再挿入の cb が on(`"cb": false` で off)、`admission` は篩が on)。`superRegion` と `bigHash` は設定を渡すだけで、空では何も起きません(SR は `sizeMB` が要ります)。
- **組み合わせの決まり**: `classifier`、`capacity`、`reinsertion`、`admission` は、どれを欠いても動きます(4 つの全 16 通りを実行して確認済み)。ただし **`capacity`(`ghost_gradient`)は `classifier` が必要**です(クラスが 1 つでは、容量を配る相手がいません。`navyPlacementSizeThresholds` の静的な分類がある場合は書かなくても構いません)。**`bigHash` と `admission.bigHash` は `navyBigHashSizePct > 0` が必要**です(BigHash のキャッシュ領域が 0 だと何も起きないため)。どちらも、守っていないと起動時にエラーで止まります。`proposed` 自体を書かなければ、提案手法はすべて無効です。
- 従来のフラットなキー(`navyOtsuParams` など)も、そのまま使えます。**同じ設定を両方に書くとエラー**です(どちらが効くか分からなくなるため)。
- 書き間違いは起動時にエラーになります。グループ名、`superRegion` / `reinsertion` のキー名、k=v のパラメータ名のどれでも同じです。
- 展開した結果は、cachebench の起動時に 1 行(`proposed config expanded to: ...`)出ます。
- **篩(`admission`)の `fill` の既定は 0 です**(以前は 1)。`fill=1` は、そのエンジンがまだ一度も追い出していない間は、DRAM で当たっていない物も全部入れる設定です。`fill=0` だと、立ち上がりでも「DRAM で `min` 回以上当たった物」と「ghost にある物」しか入りません。書込みは減りますが、満たすまでの時間は延びます。`fill=1` にしたいときは明示してください。
- `verify_prop.sh` は、`--otsu` などの文字列から、この入れ子形式の config を作ります(`-b` の JSON にある `proposed` や、同じ設定のフラットなキーは、このスクリプトのオプションで置き換え、`note:` を出します)。`--admission`(DRAM の篩)は任意で、**付けなければ使いません**(`--admission on` で全部既定値の篩、`--admission min=1/ghost=1/fill=0` のように値も書けます)。

## 3. 動作確認(メモリ上のデバイス。SSD に負荷をかけない)

```bash
export LD_LIBRARY_PATH=~/cachelib-ru/opt/cachelib/lib:~/cachelib-ru/opt/cachelib/lib64
~/cachelib-ru/build-cachelib/cachebench/cachebench \
  --json_test_config sample_ru.json --stop_ops 2000000 \
  --progress_ops 1000000 --progress_ops_stats_file /tmp/op.log
```

`sample_ru.json` は `/dev/shm/navy.dev` を使います。実 SSD で測るときは `nvmCachePaths` を書き換えてください。

## 3b. 機能がすべて動くかの確認(`verify.sh`)

ケースごとに cachebench を 1 回ずつ走らせます。デバイスに STOP バイト書いたら止め、各機能が動いた証拠になるカウンタ(SR reclaim、PID、RUH Update、Trim、Nemo など)を PASS / FAIL で判定します。統計は 3 軸で出ます(`bytes.log` / `ops.log` / `time.log`)。
- 統計ファイル(`bytes.log` / `ops.log` / `time.log`)は、既定では全行を残します。`SLIM_STATS=1` を付けて実行したときだけ、判定と集計のあとで小さくします(`slim_stats`、fdp_lib.sh)。そのときは WARMUP / STOP / FINAL の各ブロックは全行を残し、途中のブロックは曲線に使う行だけを残します(ヒット率、NVM の Get / Put と書込量、NAND バイト、レイテンシ p50 / p99、SR 回収、再挿入、受け入れ判定)。160GB の実行で `bytes.log` が 2.5 MB から 0.31 MB(約 1/8)になります。削った行は元に戻せません。verify_prop.sh と kvsweep.sh も同様です。

```bash
# 実 NVMe: NVM 15GiB、30GB 書いたら停止、15GiB でウォームアップ(既定値)
sudo ./verify.sh -L ~/cachelib-ru -d /dev/nvme0n1

# FDP SSD を実際に使う / 自分の oracleGeneral トレース / CacheLib 付属の workload
sudo ./verify.sh -d /dev/nvme0n1 --fdp on
sudo ./verify.sh -d /dev/nvme0n1 -T /data/trace.oracleGeneral.zst --repeat-trace
sudo ./verify.sh -d /dev/nvme0n1 -W cachelib:ssd_perf/kvcache_l2_wc   # 一覧: --list-workloads

# SSD を使わずに、メモリ上で短く確認
./verify.sh -d /dev/shm/navy.dev -c 2GiB -m 256MiB -s 3GB -w 1GiB --sim-ru 64MiB
```

| ケース | 中身 | 主な判定 |
|---|---|---|
| base | 元の CacheLib(比較の基準) | 正常終了、3 軸のログ |
| sr | PID ごとの SR、サイズで PID、II 再挿入、LRU | `sr_reclaims`、2 つ以上の PID、`ruh_updates` |
| sfifo | sr + SFIFO + II のヒット段 + 容量下限 | SFIFO+下限の選択器が有効 |
| noruh | sr で RUH Update off | `ruh_updates = 0` |
| trim | sr で Trim on | `device_trims > 0` |
| log / nemo | sr + BigHash log / Nemo | `log_ru_evictions` / `nemo_flushes` |

- 書き込みの総量は「ケース数 × STOP」です(既定 7 × 30GB)。`--cases "base sr"` で絞れます。
- ブロックデバイスは中身を全部上書きします。始める前にデバイスパスの入力を求めます(`--yes` で省略)。マウント中なら止まります。
- `--fresh` を付けると、各ケースの前に、NVMe の Trim(`nvme dsm --ad`、名前空間全体)でデバイスを空にします(`blkdiscard` は使いません。処理は `fdp_lib.sh`)。前のケースの GC を持ち越さないためです。
- ブロックデバイスでは `writeAmpDeviceList` を自動で設定し、cachebench が SSD 内部の書き込み量(NAND)とデバイス WAF(NAND ÷ ホスト書込)を出します。FDP SSD なら FDP 統計ログ(Log Page 22h の MBMW)を使うのでベンダーを問いません。FDP でない SSD はベンダー別の SMART ログ(Samsung, Intel, Seagate など)を使い、どちらも取れなければ WARN になります。nvme-cli 2.x(`nvme fdp stats` が使える版)と root 権限が必要です。FDP の値はエンデュランスグループ単位なので、同じグループの他の namespace への書き込みも含みます。
- 結果は `OUT/summary.tsv`(hit 率、NVM hit、byteMiss、書込バイト、WAF)、詳細は `OUT/<case>/`。
- `-n` を付けると、設定 JSON とコマンドを作るだけで、実行はしません。
- `navyBlockSize` はデバイスの LBA サイズに合わせて自動で決めます(4096 以上)。実デバイスは O_DIRECT で開くので、cachebench の既定値 512 のままだと、4KiB LBA の NVMe では `Device.cpp:625 [sync] IO error ... errno=22 (Invalid argument)` が出ます。自分で cachebench を動かすときも `"navyBlockSize": 4096` を入れてください。

## 3c. FDP SSD で GC が起きないことの確認(`verify.sh --gc-check`)

SR 単位の削除 + RUH Update + Trim で、デバイス側 GC(NAND 書込 > ホスト書込)が起きないかを実 SSD で見ます。

```bash
sudo ./verify.sh -d /dev/nvme1n1 --fdp on --gc-check -L ~/cachelib-ru
```

- 既定で、ケース `base noruh sr trim`、300GB 書込、CDN 風の合成負荷(`-W cdn`: 2KB〜1MB、get 90%)、BigHash off、各ケース前に NVMe の Trim を行います。`--cases` `-s` `-W` `--bighash-pct` で上書きできます。
- BigHash を切るのは、BigHash のインプレース更新が GC を起こして SR の結果を隠すためです。
- 判定は、ホスト書込が `--waf-window`(既定 20GB)以上の窓で測ったデバイス WAF(ΔNAND ÷ Δ物理書込)の、後半の最悪値です。NAND の統計は遅れて反映されるので、1 区間だけだと 0.2 や 2.1 のように散らばります。`sr` `trim` は `--waf-max`(既定 1.10)以下なら PASS。`base` `noruh` は超えれば「GC が見えている」として PASS(見えなければ WARN。NVM を SSD の大半にするか、書込を増やす)。
- 区間ごとの値は `OUT/<case>/waf_interval.tsv`(累計書込 GB、区間 WAF)。`--progress-bytes` を小さくすると細かくなります。
- NVM サイズ(`-c`)は、`--gc-check` では既定で `max`(デバイス全体を GiB 単位に切り下げ)です。`verify.sh` `verify_prop.sh` `kvsweep.sh` はどれも `-c max` が使えます。サイズは CacheLib が region / SR の単位に切り下げます(デバイス容量を超えたときだけエラーです)。

### RU サイズと RU ごとの書込量の確認(`[RUDIAG]`)

- **RU サイズ**: SR を使うとき、cachebench は起動時に RUH 0 だけへ RUH Update をかけて新しい RU にし、その RUAMW(書き込める残り)を RU サイズとして、SR をそれに合わせます(SR を使わないときは何も出しません)。容量はハンドルでなく RU ごとに決まるので 1 本で足り、各 SR は最初の書込の前に自分のハンドルを更新します(RUNS は名目上の値なので使いません。ログに `FDP: RU size ... from RUAMW of a fresh RU (RUNS ...)` と出ます)。subRegion は 16〜256MiB で RU を割り切れる大きさ(IO アラインメントの倍数)から選びます。見つからなければ設定の SR のままで、警告が出ます。
- **RU ごとの記録**: RUH Update のたびに、`[RUDIAG] h= upd= before= after= host= unpl= dev=` を `out.log` に記録します。`verify.sh` / `verify_prop.sh` は、これを `ru_diag.tsv` にまとめます。
  - `before_B` / `after_B`: Update 直前 / 直後の RUAMW(RU に書ける残り)。RUAMW は、ホストの書込だけでなく、その RU へのあらゆる書込(GC のコピー、パディング)で減ります。シミュレーションでは -1 です。
  - `host_B`: 前回の Update から今回までに、**CacheLib がそのハンドルで書いたバイト数**。SR 1 個ぶんになるはずです。
  - `unpl_B`: 同じ期間に、ハンドルなしで書いたバイト数。FDP デバイスでは、ハンドル 0 の RU に入ります。
  - `dev_GB`: その時点までのデバイス書込量です。WAF のグラフと照らし合わせるのに使います。
  - `ru_cap_B`: 前回の `after_B`。つまり、その SR が受け取った RU の容量です。
  - `taken_B`: RUAMW から見た、RU が実際に消費した量。`dev_B` = `taken_B` − `host_B` です。正ならデバイス自身がその RU に書いた量、負なら RUAMW の反映の遅れです。
  - `case`: `exact`(1 対 1)、または次のタグの組み合わせです。
    - `host`: CacheLib 側。書いた量が SR 1 個ぶんと違う。
    - `unpl`: ハンドルなしの書込が混ざった。
    - `cap-` / `cap+`: RU の容量が SR より小さい / 大きい。デバイス側です。
    - `spill`: SR の一部が 2 個目の RU にあふれた。
    - `open`: 書きかけの RU を残した。
    - `dev+` / `dev-`: `dev_B` が正 / 負。
  - 集計は 4 行で出ます。`host`(CacheLib 側)、`RU`(容量のばらつき、あふれ、書きかけ)、`device`(デバイス内部の書込)、`cause`(どれが当てはまるか)です。`first` の行は、最初のずれが起きたデバイス書込量を示します。
  - 以前のビルドのログ(`host=` がない)も解析できます。この場合は「CacheLib は SR 1 個ぶん書いた」と仮定し、RU 側だけを判定します。出力済みのログを解析し直すには: `. ./fdp_lib.sh; rudiag_report OUT/trim/out.log /tmp/ru.tsv`
  - `verify.sh` は、正の `dev_B` の合計を、`NAND - physical`(NAND とホストの書込の差)と並べて表示します。`summary.tsv` には `ru_extra_n`(`exact` でない回数)と `ru_extra_GB`(正の `dev_B` の合計)を出し、0 でなければ警告にします。シミュレーションでも、CacheLib 側(`host`)だけは判定します。
- カウンタ:
  - `navy_device_ru_left_nonzero` / `navy_device_ru_left_bytes`: Update 直前の RUAMW が 0 でなかった回数と、その合計。
  - `navy_device_ruh_update_no_handle`: ハンドルが -1 で、Update が出なかった回数。0 でなければ FAIL です。
  - `navy_bc_ruh_order_timeouts`: 前の SR の書込完了を待ちきれず(10 秒)に、次の SR を始めた回数。0 でなければ FAIL です。「前の SR」は同じ placement で 1 つ前に**割り当てた** SR です(最初に書いた順ではありません。書いた順で待つと、後から割り当てた SR を待ってバッファが回らなくなることがありました)。
  - `navy_device_write_errors` / `navy_device_read_errors`: FDP のパススルー IO は分割されないため、1 回の IO は `max_hw_sectors_kb` と `max_segments × 4 KiB` の小さい方に抑えます(ログ: `Max Transfer size: N`)。これを超えると、バッファが物理的に散らばったときにカーネルが EINVAL で失敗させ、その SR は RU とずれます。
  - `navy_device_unplaced_bytes`: ハンドルなしで書いたバイト数。
- RU の中の単位(BlockCache の subRegion、BigHash log モードのバッチ、Nemo の Set-Group)は、すべて同じ規則で選びます: IO アラインメント(と bucket)の倍数で RU をちょうど割り切る大きさのうち、設定値に最も近いもの。設定値から変わったときは、ログに `... := N B (divides RU ...)` が出ます。

### SR の WAF の出どころを調べる(`--sr-matrix`)

```bash
sudo ./verify.sh -d /dev/nvme0n1 --fdp on --gc-check --sr-matrix --clean-sr 3 -L ~/cachelib-ru
```

`sr`(adoption あり・再挿入あり)、`sr_noadopt`(adoption なし)、`sr_norein`(再挿入なし)、`sr_noadopt_norein`(どちらもなし)の 4 ケースを、毎回まっさらな SSD で走らせます。`summary.tsv` の `adoptions` `reinsertions` `rein_drops` `win_waf_worst`(窓の WAF の最悪値)`win_waf_half`(後半全体の WAF)を並べて、どの要因で WAF が増えるかを比べられます。`_norein` のケースは、再挿入が 0 であることも確認します。

`--trim-matrix` は、同じ 4 通りを、回収した SR を Trim する設定で走らせます(`trim`、`trim_noadopt`、`trim_norein`、`trim_noadopt_norein`)。`sr_*` のケースは回収した SR を Trim しないので、古いデータは、同じ LBA に書き直されるまで、デバイスからは有効に見えます。両方を比べると、WAF の超過が「Trim しないことで残る、見かけ上有効なデータ」から来ているかを見分けられます。

```bash
sudo ./verify.sh -d /dev/nvme0n1 --fdp on --gc-check --trim-matrix --clean-sr 3 -L ~/cachelib-ru
```

ケースは `--cases` で自由に組み合わせられます(例: `--cases "sr_noadopt trim_noadopt"`)。

### adoption(`navyAdoptSR`、`--no-adopt`)

SR モードで空き SR がないとき、回収中の再挿入は、回収中の SR の空いた先頭を借りて(adopt して)書きます。借りた SR は、回収の終わりで trim できず、古い RU が一部有効なまま残るので、SSD 側 GC の原因になりえます。`--no-adopt`(cachebench では `"navyAdoptSR": false`)は、これを止めます。再挿入はなくならず、空き SR が足りないときは保留され、保留が上限を超えると破棄されます(`navy_bc_reinsert_deferred_drop`)。足りなければ `--clean-sr` を増やしてください(増やした分、NVM の容量が減ります)。`verify.sh` `verify_prop.sh` `kvsweep.sh` で使えます。

## 3d. BigHash なし KV の簡易スイープ(`kvsweep.sh`)

自分の KV 設定(MetaKV など)を `-b` で渡し、元の CacheLib(`base`、`reg:`)と SR(`sr:`)を、空き予約・in-mem バッファ数・スレッド数を変えて比べます。実行中に CPU、`/proc/diskstats`(書込・読出 MB/s、使用率)、VSZ/RSS を `--sample` 秒ごとに記録します(`iostat` があれば `iostat.log` も)。

```bash
# まず基準だけ(300GB 書込)
sudo ./kvsweep.sh -d /dev/nvme1n1p2 -b my_metakv.json -c 240GiB -s 300GB --arms base -L ~/cachelib-ru
# 全アーム
sudo ./kvsweep.sh -d /dev/nvme1n1p2 -b my_metakv.json -c 240GiB -s 300GB -L ~/cachelib-ru
```

- アーム: `base`(設定そのまま、BigHash off)、`reg:CLEAN:BUFS:THREADS`(元の CacheLib 側の調整。BUFS ≥ 2×CLEAN)、`sr:SRMB:CLEANSR:BUFS:THREADS`(SR モード)。
- `OUT/summary.tsv` に、ops/s、ヒット率、CPU(コア数換算)、VSZ/RSS ピーク、ディスク書込・読出・使用率、APP/Dev WAF が出ます。
- `ops/s` は総 ops ÷ 実行時間です(ウォームアップ込み)。推移は `time.log` / `bytes.log` で見てください。
- SR アームの再挿入などは `verify.sh` の `sr` ケースと同じ最小構成です。提案手法の分類器や ghost cache 等の設定は含みません。

## 3e. 提案手法の動作確認(`verify_prop.sh`)

SR 単位の削除、サイズ分類(otsu)、ghost cache による容量配分、再挿入閾値、DRAM の篩(`--admission` を付けたときだけ)が実際に働いたかを、カウンタで PASS/FAIL 判定します。SR と RU が 1 対 1 に対応しているか(`RUDIAG`)、バッファ・空き SR が足りたか(`sr_no_buffer`、`sr_no_free`、`deferred_drop`)も見ます。

```bash
sudo ./verify_prop.sh -d /dev/nvme1n1 --fdp on -c 240GiB -s 300GB -W my_metakv.json -L ~/cachelib-ru
./verify_prop.sh -d /dev/shm/p.dev -c 2GiB -m 400MiB -s 4GB --fdp sim --sr-mb 256 --clean-sr 1 -t 8   # RAM
```

**実行前に知っておくこと**
- ブロックデバイスを指定すると、中身が消えます。実行前に Trim をかけ(`--no-fresh` で省略)、`--yes` がなければデバイスのパスの入力を求めます。
- `-s` は、デバイスに書いたバイト数(NAND ではなくホスト書込)で止まる量です。`-c max` は、デバイス全体を GiB 単位に切り下げた量です。
- すべて PASS(WARN は可)なら終了コード 0、FAIL が 1 つでもあれば 1 です。結果のファイル(`out.log` `bytes.log` `time.log` `config.json` `cmd.sh`、`--fdp on` のときは `ru_diag.tsv` も)は `-o` の出力先に残ります。

**負荷(`-b` / `-W`)**
- `-b` なし(= `-W synthetic`)なら内蔵の合成負荷(サイズ 100B〜200KB、スレッド数は `-t`、DRAM は `-m`)です。
- `-b FILE.json`(= `-W FILE.json`、`verify.sh` と同じ書き方)なら、自分の cachebench 設定を使います。このとき、負荷とスレッド数は JSON のものが使われ(`-t` は効きません)、DRAM も JSON に `cacheSizeMB` があればそれが使われます(`-m` は、なければ効きます)。`navy*` と `nvm*` の設定は、スクリプトが作り直します(残るのは `navyReaderThreads` `navyWriterThreads` `navyParcelMemoryMB` `navyBigHashBucketSize`)。`numOps` は 10<sup>12</sup> にして、`-s` で止めます。
- JSON の `traceFileNames` が相対パスなら、JSON と同じディレクトリのトレースを使います。トレースが開けないと、cachebench はエラーを出さずにすぐ終わるので、`FAIL trace file not found` を出します。
- JSON が `"repeatTraceReplay": true` でも、**false に直して実行します**(トレースは 1 回だけ再生し、終わったら実行も終わります。直したときは `note:` を 1 行出します)。トレースが `-s` で指定した書込量より短いと、STOP に届く前に終わります。そのときは `--repeat-trace`(`true` のまま繰り返す)か、小さい `-s` にしてください。`kvsweep.sh`(`-b`)と `verify.sh`(`-W FILE.json`)も同じです。

**主な既定値と、本番では替える値**
- 提案手法の文字列(`--otsu` `--cap-policy` `--cap-params` `--reinsert` `--reinsert-placement`)の既定は smoke 用です。本番の値に置き換えてください。`--admission`(DRAM の篩)はオプションで、付けなければ使いません。
- SR の大きさは `--sr-mb`(既定 1024 MiB)です。`--fdp on` のときは、デバイスの RU の大きさ(RUAMW から読み取った値)に置き換わります。region は 16 MiB なので、SR は SR ÷ 16 MiB 個の region(= SubRegion)でできています(RU 64 MiB なら 4 個)。
- バッファ数は、`--bufs`(既定 8)と、`2 × navyCleanRegions`(`navyCleanRegions` は `--clean-threads − 1`、最低 1)の大きいほうです。CacheLib は、さらに「配置(クラス)の数 × 2」を下限にします(既定の otsu はクラス 2 つなので 4)。バッファ 1 個は region 1 個分です。
- `--sfifo R,R,..` は SR の追い出し順を変えます(`navySegmentedFifoSegmentRatio`)。指定なし = LRU、`1` = FIFO、`2,1,1` のように 2 つ以上 = Segmented FIFO です。結果の「SR eviction order」に、追い出し順が設定どおりか、セグメントごとの SR 数、降格数が出ます。`--sfifo-sr-pct` は別パッチ(5b)が必要です。

**結果の見方**
- `WARN navy_bc_sr_no_buffer` / `sr_no_free` は、バッファや空き SR を待った回数があるという意味で、エラーではありません(WARP の既定で数万回は普通です)。多いと ops/s が下がります。`--bufs` や `--clean-sr` を増やすと減ります。
- WARP(模擬 FDP SSD、SFIFO 中心)で、CleanSR 1〜8、clean-threads 1〜8、負荷スレッド 2〜32、バッファ 4〜30 を試し、エラーも WAF の増加も出ませんでした。変わるのは、待つ回数と ops/s だけです。実機では未確認です。

## 3f0. スクリプトが動く環境かの確認(`check_env.sh`)

計測マシンにこの `deploy/` を置いたら、最初に流します。SSD には触れません(SSD 側は次の `preflight.sh`)。

```bash
./check_env.sh -L ~/cachelib-ru              # 静的な確認(1 分以内)
sudo ./check_env.sh -L ~/cachelib-ru --run   # + /dev/shm 上で eval6.sh を 3 条件(base, sr, prop)実行し、レポートまで作る(1〜2 分、空き 5GiB)
```

確認すること:スクリプトが呼ぶコマンド(bash 4 以上、python3 3.6 以上、nvme、systemd-run、sysstat、fio)、全スクリプトの構文と改行コード(Windows から写すと CRLF になり bash が動かない)、CacheLib の木が「v20240621 + `install.sh` のパッチ」と一致するか(付録パッチが入っていれば見分けます)、cachebench がそのソースより新しいか、ライブラリが解決できて起動するか、`eval6.sh -n` が通り、sr の再挿入が ii_per_hint になっているか、prop の設定が回収スレッド 4・バッファ 16・ii_per_hint・空き SR 4・LRU・ユーザー logical での停止になっているか。見張り(`eval6.py mon`)が、偽の試験で「最終統計のあとで固まった」「途中で止まった」を見分けて止めるか(root 不要、約 15 秒)。`--run` では、実際に止まる位置が `nvmUserB` であること、ii_per_hint で `navy_bc_insert_wait_rewrite` が 0 であること、sr の再挿入が自分の配置(配置 1)に入ること、`eval6_report.py` の出力ができることも見ます。`--keep` で出力を残します。

## 3f. 実験前の検証(`preflight.sh`)

マシン(kernel、nvme-cli、cachebench のパッチ)、SSD(FDP 対応、`nvme fdp configs` の RU nominal size、RUH status、統計)、設定(SR 数、clean threads の範囲、RAM に収まるか)を、デバイスに書かずに確認します。

```bash
sudo ./preflight.sh -d /dev/nvme0n1 -L ~/cachelib-ru -c max -m 40GiB --sr-mb 1024 --clean-sr 2 --bufs 8 --clean-threads 4
sudo ./preflight.sh -d /dev/nvme0n1 -L ~/cachelib-ru --run     # さらに 2GB 書く煙テスト(中身は消えます)
```

`--run` は `verify_prop.sh --fdp on` を 2GB だけ走らせ、起動ログの `FDP:` の行から、CacheLib が RU サイズを読めたか(`nvme fdp configs` の値と一致するか)を判定します。FAIL が出たら、実験の前に直してください。

## 3g. 評価実験(`eval6.sh`):条件 × config、3 台並列

1 つの config を 1 台の SSD に割り当て、条件を順に測ります。SSD 3 台なら 3 つの config を同時に進めます。各プロセスは自分の CPU の組とメモリ上限の中だけで動くので、スレッドの多い config が他の試験を遅くしません。

```bash
sudo ./eval6.sh -n -c kv.json -c cdn.json -c blk.json -L ~/cachelib-ru -o ./ev1   # DRY RUN(装置に何も書かない)
sudo ./eval6.sh    -c kv.json -c cdn.json -c blk.json -L ~/cachelib-ru -o ./ev1   # basic -> main
sudo ./eval6.sh    -c kv.json -c cdn.json -c blk.json -L ~/cachelib-ru -o ./ev1   # 途中で止めたら同じコマンドで再開
```

**config の一覧(`-C`)**:config が多いときは、会社(トレースの提供元)と種類(KV、CDN、Storage など)ごとに on/off できる一覧ファイルにまとめます。書式は bash です(例:`eval6.configs.example`)。

```bash
CONFIG_DIR=/data/cachelib-configs                  # 相対パスの起点(省略時は一覧ファイルの場所)
COMPANIES=("1|Meta" "1|Twitter" "0|Alibaba")         # 会社別 on/off
TYPES=("1|KV" "1|CDN" "0|Storage")                  # 種類別 on/off
CONFIGS=(                                           # 個別 on/off | 会社 | 種類 | CONFIG_DIR からの相対パス
"1|Meta|KV|meta/kvcache_202401.json"
"0|Twitter|KV|twitter/cluster17.json"
)
```

```bash
sudo ./eval6.sh -n -C configs.list -o ./ev1    # 一覧の on/off 表と、実行の順が出ます
```

- 動かすのは、個別・会社・種類の 3 つとも on の行だけです。実行の順は「条件ごと、その中は一覧の上から」です(下の `main`)。
- FAIL:`COMPANIES` / `TYPES` に無い名前(綴りの誤り)、書式の誤り、同じ config が 2 回 on、on の config が無い。off の行の誤りは WARN。CRLF の改行でも読めます。
- 途中まで測った出力先で on/off を変えても続けられます。測定済みの試験はそのまま使い、新しい config は列の後ろに加わります。
- 出力の名前は `会社-種類-ファイル名`(例:`main/Meta-KV-kvcache_202401/prop/`)、`summary.tsv` には company と type の列が付きます。
- 測定済みの出力先に DRY RUN を流しても、その中身は変えません(`-o/dry-run/` に書きます)。測定済みの試験の `config.json` / `cmd.sh` は、本番でも書き直しません。

**追い出しの方式は全条件で共通**:config の `navySegmentedFifoSegmentRatio`(FIFO / 分割 FIFO)を外し、どの条件も LRU にします(SR の条件では SR 単位、ほかは Region 単位)。条件の差は「削除の単位」と「再挿入」だけになります。config のままの方式は、追加条件の `orig` で測ります。

| 条件 | 内容 |
|---|---|
| `base` | config + LRU(通常の CacheLib) |
| `norein` | `base` から再挿入を外す(Region 単位の管理だけ) |
| `sr` | `base` + SR 単位の削除(SR = RU。RU の大きさは CacheLib が RUAMW から読む)。再挿入は config の方針(`navyHitsReinsertionThreshold` など)が判定し、書く先は `prop` と同じ規則(`--reinsert-placement`。既定 `ii_per_hint` で配置 1)なので、新規挿入は書き直しを待ちません。config に再挿入がなければ何もしません。ほかは config のまま |
| `sr_norein` | `sr` から再挿入を外す |
| `prop` | `base` + 提案手法(SR、Otsu の分類、ghost による容量配分、cb の再挿入)。再挿入は既定でクラスごとの再挿入用の配置(`--reinsert-placement ii_per_hint`。クラス 0, 1 に対して配置 2, 3)に書くので、新規挿入は書き直しを待ちません。容量配分はその配置を元のクラスの容量として数えます(`ii-class-capacity` パッチ)。`ii` は全クラス共有の再挿入用の配置で、クラスが混ざり容量配分の外になります。`pi` は同じクラスに書き、新規挿入が書き直しを待ちます(`navy_bc_insert_wait_rewrite`)。`ii_per_hint` は配置を 4 つ使うので、SR は「配置 4 + `--clean-sr` + 1」個以上必要です(足りなければ計画で FAIL)。再挿入は cb だけが判定するので、config の `navyHitsReinsertionThreshold` / `navyProbabilityReinsertionThreshold` は消します(使われないため。`--reinsert ""` で cb を外したときは残し、それが判定します) |
| `prop_nocap` | `prop` から容量配分を外す(BMR 保護なし) |
| `base_end` | `base` をもう一度、その config の最後に。`base_end` − `base` は「順番だけ」で変わった量(SSD の摩耗・温度・状態など)。`summary` が各条件の効果と並べて `drift.tsv` に出し、効果の 25% を超えると LARGE と表示します(その大きさの条件差は、順番と実行ごとのばらつきから区別できない、の意味。1 回の再測定では順番とばらつきは分けられません)。要らなければ `--conds` から外します |

**追加条件(`--extra`)**:上の 6 条件と `base_end` が主です。追加条件は `norein` のあと、SR の条件の前に、`base` と違いが出る config だけで走ります(違いが出ない config では飛ばし、計画の `note:` に理由が出ます)。済んだ出力先に同じコマンドを流せば、足りない分だけが走ります。

| 追加条件 | 走る config | 答える問い |
|---|---|---|
| `orig` | `navySegmentedFifoSegmentRatio` がある | config のままの FIFO / 分割 FIFO。`orig → base` が LRU にした効果 |
| `base_cr16` | 再挿入がある | `base` の空き Region を 16、バッファを 32 にしたもの。`base` は書き直す先の Region が空いていないと、残すはずの物を捨てます(`navy_bc_reinsertion_errors`)。SR モードは待って書き直します。`base → base_cr16` がその差、`base_cr16 → sr / prop` が残りの効果です |
| `base_nobh` | BigHash を持つ KV | `base` から BigHash を外したもの。`base → base_nobh` が BigHash をやめた効果、`base_nobh → sr / prop` が手法の効果(SR の条件も BigHash 0 のため、`base` との差には両方が混ざります) |

- 既定(`auto`)は 3 つとも。`--extra none` で主だけ、`--extra orig,base_cr16` で選べます。`--conds` を書いたとき(調整用の `--conds base,prop` など)は、`--extra` を書かない限り追加しません。
- 書込量は、総量でなく 1 要求あたり(`summary.tsv` の `dev_B_per_op_warm`)で比べます。止める基準がユーザー挿入の量なので、ヒット率が高い条件ほど多くの要求を処理しているためです。
- アプリ WAF は `app_waf_user_warm`(デバイス書込 / ユーザー挿入)で見ます。`app_waf` は分母の logical に再挿入も入るので、再挿入による増加が見えません。
- `writes.tsv`:warmup 後の書込の内訳(ユーザー挿入、再挿入、`base` が残すはずだったのに捨てた量)と、`base` との差。`explained_pct` は、再挿入の増加分のうち、`base` 自身も残すと判定していた量(`dropped_GiB`)の割合です。捨てた物はあとでミスして再び書かれることがあり、キャッシュの中身も変わるので、100% にはなりません(超えることもあります)。因果の裏付けは `base_cr16` の実測で示します。

**RU Update と条件の順番**:既定では全条件を測ります。順番は、RU Update を出さない条件(`base`、`norein`、`orig`、`base_cr16`、`base_nobh`)が先、RU Update を出す SR の条件(`sr`、`sr_norein`、`prop`、`prop_nocap`)が後、最後に `base_end` です。`--fdp on` では、ある SSD で SR の条件を始めるのは、その SSD の先の試験がすべて済んでからです。先の試験が 1 つでも失敗していれば SR の条件は始めず、理由を表示して終わります(直して同じコマンドで再開)。順番は SSD ごとで、ほかの SSD の先の試験は待ちません。RU Update を一切出したくないときは `--ruh-update no` を付けます(SR の条件を計画から外します。`--conds` で名指しすると FAIL)。`eval6.sh` は、古い cachebench(FDP を有効にすると `base` でも起動のたびに全ハンドルへ RU Update を出す)を見つけると、始める前に FAIL で止まります。各試験のあとも、ログの `RUH Update: off` を確かめます(`no-ruh-update`)。

```bash
sudo ./eval6.sh -n -C configs.list -L ~/cachelib-ru -o ./ev-base --conds base   # base だけ測るとき。まず DRY RUN
sudo ./eval6.sh    -C configs.list -L ~/cachelib-ru -o ./ev-base --conds base
```

RU Update を出せない SSD では、`preflight.sh` の実機での試し書き、`verify.sh`、`verify_prop.sh` を `--fdp on` で使わないでください(SR を使うので RU Update が出ます)。

**Region と空き Region**:SR を使わない条件は、config の `navyRegionSizeMB` をそのまま使います。SR の条件だけは、Region を RU の約数(16〜256MiB で設定値に最も近いもの)に書き換え、空きは `--clean-sr` 個の SR です。設定値が RU の約数でない config では、`base` と SR の条件で Region の大きさ(とバッファの総量)が違い、その差も条件の差に入ります(計画の `note:` に出ます)。`navyCleanRegions` は、元の config の値が `--clean-regions`(既定 4)以下ならそのまま、超えていれば 4 にします(たとえば 161 は、空き 21GB とバッファ 322 面の DRAM を使うので採りません)。`navyCleanRegionThreads` も、元の値が `navyCleanRegions + 1` 以下ならそのままです。回収スレッド `navyCleanRegionThreads` は `--clean-threads`(既定 4)で全条件共通です(CacheLib の制約で `navyCleanRegions` は 3 以上に上げます)。バッファは `--bufs`(既定 16)で全条件共通です(下限は `navyCleanRegions × 2`。14 以上で `navy_bc_sr_no_buffer` が 0 になった測定に合わせています)。空き SR は `--clean-sr`(既定 4)です。元の値が小さい config では、通常の CacheLib の空き(Region 数個)が SR モードの空き(SR 1 個)より小さくなります。元の config をなるべく変えないための選択です。RU の大きさは `nvme fdp configs` で読みます(読めなければ `--sr-mb`。`--ru-mb` で上書き)。計画の表示の `note:` に、変えた値が出ます。

**BigHash**:KV 系の config(generator が `replay` / `binary-replay`。`--kv yes|no` で強制)では、SR 単位の条件(`sr`、`sr_norein`、`prop`、`prop_nocap`)で BigHash を 0 にします。`base` と `norein` は config の `navyBigHashSizePct` のままで、`base_nobh` は 0 にします。KV 系でない config(`block-replay` など)は、どの条件でも変えません。

全条件で共通にそろえるもの: FDP on(`navyQDepth` が 0 なら 1)、バッファ数(`--bufs`。SR では SubRegion の大きさが変わることがあり、総量は少し変わります)、parcel、DRAM、スレッド数、`repeatTraceReplay` は false。永続化(`cacheDir`、`usePosixShm`)は外します(残っていれば WARN)。

**3 つの段階**
1. `basic`:サーバそのもの。各 SSD を Trim → 10 秒待ち → fio(128k 順書込、4k ランダム読み)、3 台同時の順書込、トレースの読み出し速度、システム設定。`--basic-dir` に `done` があれば飛ばします。
2. `main`:全試験を 1 本の列にし、条件ごとに並べます(全 config の `base` が先頭、次に全 config の `norein`、…)。条件の中の config の順は、トレースのバイト数が多い順です(`--order size`、既定。長い仕事を先に割り振る LPT)。CDN のような大きい config 3 つが、最初に 3 台へ 1 つずつ固定されて並走し、小さい config は、`base` のあと先に空いた SSD が順に取ります。一覧の順にするなら `--order list`。空いた SSD は、待たずに次の試験を取ります(波はなく、SSD どうしは待ち合わせません)。取るのは「その SSD に固定された config」か「まだどこにも固定されていない config」の試験で、取った config はその SSD に固定されます。こうして、1 つの config の全条件は同じ SSD で測ります(条件の比較に SSD の差が入らない)。全 config の `base` が先に流れるので、各 config のピーク RSS が早くわかります(判定の行の `peakRSS=`、`mon.csv`)。
   - 各試験の前に、その SSD を Trim し、その config のトレースのページキャッシュだけを捨て(並走中の他の試験のキャッシュは残す)、10 秒待ちます。
   - メモリ上限は、1 試験あたり(RAM − 予約)÷ SSD 台数です(`--mem-max` で変えられます)。config の固定分(DRAM、バッファ、parcel、ハッシュ表)がこれを超えると FAIL です。
3. `calib`(`--phase calib` を付けたときだけ):以前の短い校正(単体と 3 台同時)と `budget.json`。`main` には要りません。

**縮退と再開**:開始時に応答しない SSD、Trim や fio に失敗した SSD、I/O エラーで試験が失敗しその後応答しない SSD は外し(`degraded.txt`)、残りで続けます。外した SSD に固定されていた config は、別の SSD に移ります(済んだ試験は残します)。止めたあとは同じコマンドで再開し、済んだ試験(`done`)は測り直しません。旧版(波の方式)で済んだ試験も、そのまま使います。設定が変わった済みの試験(たとえば `navyCleanRegions` の規則が変わった)は、`試験.stale-ハッシュ` に名前を変えて残し、測り直します。

計測区間:warmup 1TiB、stop 15TiB(ユーザーの挿入で書いた logical バイト。再挿入の書き直しは含みません。CacheLib の `navy_bc_logical_written` は再挿入も数えるので、ユーザー分だけの `navy_bc_user_logical_written` を足しています(`cachelib-v20240621-user-logical.patch`)。全条件が同じ量のユーザー書込で終わります。`--byte-axis device` で以前のデバイス書込量の基準に戻せます)、統計は 50GiB ごと / 1M ops ごと / 10 分ごと(`bytes.log` / `ops.log` / `time.log`)。FINAL ブロックには、累積と Warmup 後の両方が入ります。結果の一覧は `summary.tsv` です(Warmup 後のヒット率、byteMiss、1 要求あたりのデバイス書込、再挿入の失敗数、スループット、デバイス WAF、ピーク RSS、平均 CPU 使用コア数)。続けて `eval6_report.py` が `OUT/report/` に集計とグラフを作ります。`final.csv`(1 試験 1 行。base 比、再試行の内訳 `sr_no_free` / `sr_no_buffer` / `insert_wait_rewrite` を含む)、`series.csv`(区間ごとの値。縦長の形式)、`report.html`(棒グラフ、再試行の内訳、設定ごとの時間変化)です。途中の結果や別の出力先でも、`./eval6_report.py OUT [OUT ...] -o DIR` で作り直せます(`--x user` で横軸をユーザーの logical 書込量に、`--x bytes` でデバイス書込量に。`--extra REGEX` で集める counter を追加)。

**資源の分け方と記録**
- CPU:オンラインの CPU だけを、物理コア単位で 3 等分します(SMT の兄弟を別の試験に分けない)。先頭の 1 コア(`--reserve-cores`)と余りは OS と監視用です。NUMA ノードが分かれていれば、SSD と同じノードの組を割り当てます。
- CPU の専有(`--exclusive-cpus`、既定は無効):CPU の組は試験どうしを分けるだけで、OS のサービスや他人のプロセスが入ってくることは防ぎません。このオプションを付けると、試験の間だけ、ほかの全プロセス(`system.slice`、`user.slice`、`init.scope` など)を systemd の `AllowedCPUs` で予約 CPU に閉じ込め、試験は `eval6.slice` で動かします。正常終了・エラー・`--kill` で元に戻します。SIGKILL で残ったときは、`--kill` か次の開始(または再起動)で戻ります。予約 CPU は `--reserve-cores` で増やせます。`basic` の段階には効きません。CPU ごとのカーネルスレッドと割り込み、メモリ帯域、L3 は対象外です。全条件で付けるか、全条件で付けないかにそろえてください(済んだ試験と違えば WARN)。確認は `tests/t21.sh`。
- メモリ:OS 用の予約は `--mem-reserve`(既定は RAM の 1/8、最大 16GiB。RAM 32GiB なら 4GiB)です。state が `rc 137` なら強制終了で、多くはメモリ不足です(`dmesg` で確認し、`--mem-max` を上げるか SSD を減らす)。systemd の scope で `MemoryMax`(上限を超えたらそのプロセスだけが止まる)、`MemorySwapMax=0`、`TasksMax=infinity`(スレッド数の上限を外す)。systemd が無ければ `taskset` だけ(メモリ上限なし、WARN)。
- 記録:プロセスごとに RSS・ピーク RSS・スレッド数・CPU 時間・cgroup のメモリ・SSD の読み書きバイト(`mon.csv`)、システム全体の空きメモリ・各 CPU 組の使用率(試験ごとの `sys.csv`)、あれば `iostat` と `mpstat`、実行前後の `nvme smart-log`。
- 安全装置:ログが `--log-cap`(30GiB)を超えた試験、出力先の空きが `--min-free`(20GiB)を下回ったときは止めます。
- 固まった試験の見張り(`eval6.py mon`):bytes.log に最終統計(`[byte:FINAL]`)が出てから `--exit-grace`(600 秒)たっても終わらない試験は、終了処理で固まったとみなします。全スレッドのスタックを `hang_bt.txt` に残して止め、`hung_at_exit` を付けます。データはそろっているので、試験は WARN(`HUNG-AT-EXIT`)として済み(`done`)にし、summary の state に `hung at exit` と出ます。最終統計の前に、bytes.log・ops.log・デバイスへの書込がどれも `--stall`(2400 秒)のあいだ増えなければ、途中で固まったとみなします。スタックを残して止め、`killed` を付けて FAIL にします(再開すると測り直します)。time.log と out.log は、処理が止まっていても時間ごとに伸びるので数えません。最初の操作の前にトレースの読み込みが長い config では、`--stall` を上げてください。スタックは gdb があれば gdb で、なければ `/proc/PID/task/*/stack` で取ります。Ctrl-C は自分が起動したプロセスだけを止めます。終わった試験には設定のハッシュを残し、別の設定の結果に上書きしません。SSD はシリアル番号で覚えます。再起動で nvme の番号が入れ替わっても、同じコマンド(または新しい名前の `-d`)で再開できます。済んだ試験の `dev` ファイルは今の名前に書き換え、変更は `dev_renamed.txt` に残します。`-d` には `/dev/disk/by-id/nvme-モデル名_シリアル` も渡せます(実際の名前に直して使います)。各試験の終わりに、終了コード、Warmup と Stop の到達、FDP が有効か、SR と容量配分が条件どおりか、NAND 書込量(デバイス WAF の元。FDP 統計の MBMW)が取れたかを判定し、PASS / WARN / FAIL を出します。

**止める・再開する・権限**
- 途中で止めたいとき(別の端末から):`sudo ./eval6.sh --kill -o ./ev1`。本体と、本体が起動したもの(cachebench の scope、fio、監視、iostat)だけを止めます(他の実験の scope は名前で区別)。止めた試験には `killed`、出力先に `stopped.txt` を残し、done は付けません。同じコマンドで再開すると、止めた試験から測り直します。Ctrl-C でも同じです。
- 同じ出力先で 2 つ同時には動きません(ロック)。
- sudo で動かしても、終わるとき(正常終了・エラー・Ctrl-C・`--kill`)に出力先と basic の結果の中の root 所有のファイルを、sudo した利用者に戻します(`-o` で新しく作った親ディレクトリも)。他人のファイルには触れません。

**ログの量(数日かかる実験)**:大きいのは 1M ops ごとの `ops.log` で、デバイスの統計は小さいです。終わった試験の `ops.log`、`iostat.log`、`mpstat.log` は gzip します。

| ログ | 間隔 | 量(1 試験、1 日あたりの目安) |
|---|---|---|
| `bytes.log`(主な解析軸) | 50GiB ごと | 15TiB で 300 ブロック、試験全体で約 5MB |
| `time.log` | 10 分 | 約 2MB |
| `ops.log` | 1M ops | 1 ブロック約 16KB(実測)。10 万 ops/s で約 140MB、55 万 ops/s で約 770MB。gzip で約 1/11(実測)。cachebench は 0.5 秒ごとに数えるので、どんなに速くても 1 日 2.8GB(gzip 後 250MB)が上限 |
| `mon.csv`、`sys.csv` | `--interval`(10 秒) | それぞれ 1MB 未満 |
| `iostat.log`(SSD ごとの行) | `--interval`(10 秒) | 3 台で約 6MB |
| `mpstat.log`(CPU ごとの行) | `--mpstat-interval`(60 秒) | 約 3MB(CPU の組ごとの使用率は `sys.csv` に 10 秒ごと) |

DRY RUN で出る WARN の例:NVM が SSD のごく一部(残りは SSD の GC の予備領域になり、どの条件でもデバイス WAF が 1 に近くなる)、warmup が NVM を一巡しない、config に再挿入が無い(`norein` = `base` になる)、トレースが tmpfs にある(RAM を使う)。

## 4. FDP SSD で使うとき

NavyConfig の FDP を有効にし(cachebench: `"deviceEnableFDP": true`、io_uring が必要)、
デバイスを `nvmCachePaths` に指定します。起動ログの `FDP: N placement handles ... RU X bytes`
で読み出せた値を確認してください。

- PID: handle 0 = BigHash、1〜N−1 = BlockCache(自動)
- SR の大きさ = RU(`navySuperRegionFromDevice`、既定 true)
- RUH Update: `navyRuhUpdate`(既定 true。false にするとデバイス GC を観察できる)
- Trim: `navyTrimOnReclaim`(既定 false)

FDP SSD がない環境では `navySimFdpPlacementHandles` / `navySimFdpRuSizeMB` で模擬できます。
ioctl 部分は実機では未確認です。

詳しい機能の説明は `../ARCHITECTURE.html`。

## 5. Appendix パッチ(試作、任意)

`cachelib-v20240621-appendix-bighash-sr.patch` は、BigHash(Nemo)を BlockCache の SR に載せる試作です。
`install.sh` は本体パッチしか当てません。使うときだけ、本体パッチを当てた checkout に手で当てて、ビルドし直してください。

```bash
git -C ~/cachelib-ru apply ~/deploy/cachelib-v20240621-appendix-bighash-sr.patch
```

- 設定: `"navyBigHashMode": "sr"`(SR モードが必要)。パラメータを付けるときは `"sr:ff=0.2/step=0.02/w=1/lambda=0/hmin=1"`
- verify.sh: `--cases bhsr`(`BHSR="sr:ff=0.2/step=0"` を付けると BigHash の下限を 20% に固定)。`nemo_trim` / `bhsr_trim` は同じものに Trim on reclaim を付けたもの
- パッチを当てていない build で bhsr を指定すると、設定エラーで FAIL します。ほかのケースには影響しません。
- まだ試作段階です。段 1 の収束が遅い、ops/s が約 24% 低い、永続化に未対応(`../warp/warp_eval.html` の Appendix を参照)。

### 5b. SFIFO パッチ(試作、任意)

`cachelib-v20240621-appendix-sfifo.patch` は、SR の追い出し順を Segmented FIFO にするときの、セグメントの決め方を足す試作です(9 ファイル、約 12 KB)。BigHash パッチとは独立していて、本体パッチの上に当てます(BigHash パッチの後でも先でも可。ビルド確認は「本体 → BigHash → これ」の順)。

```bash
git -C ~/cachelib-ru apply ~/deploy/cachelib-v20240621-appendix-sfifo.patch
```

- 設定: `"navySfifoSrReinsertPct": [20, 35]`(`--sfifo R,R,..` と一緒に使う)。SR を封印するとき、その SR のうち再挿入で埋まったバイトの割合(%)を求め、しきい値を下回らない個数をセグメント番号にします。指定なしなら、これまでと同じ動き(提案手法の再挿入は pi なので、全 SR がセグメント 0 = FIFO と同じ)です。
- verify_prop.sh: `--sfifo 2,1,1 --sfifo-sr-pct 20,35`。しきい値を付けなくても、「sealed SRs by reinserted share」(封印した SR の再挿入割合の分布)が出ます。このパッチを当てていない build では、`--sfifo-sr-pct` は効かず、分布の行も出ません(必ずこのパッチを当てた build で使ってください)。
- WARP での結果は、ヒット率が FIFO と同じで、LRU より約 3 pt 低くなりました(`../warp/warp_eval.html` の SFIFO を参照)。使う利点は見つかっていません。
