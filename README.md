# Lab Monster Capture

[English](#english) | [日本語](#日本語)

## English

A REFramework script for Street Fighter 6 that records replay playback
into a single JSON file per match, for review in
[Lab Monster](https://github.com/blackinferno/LabMonsterSF6)'s Replay page:
timeline, frame meter, match analysis (punishes, whiffs, blockstring
gaps), combo list, comments, and AI review export.

**Replay only.** It does not capture live matches.
Plain Lua script — no executable.

## Install

1. Install [REFramework](https://github.com/praydog/REFramework) for SF6.
2. Copy `LabMonsterCapture.lua` into `reframework/autorun/` in your SF6
   folder or use Fluffy Mod Manager to install.
3. Start the game and open the REFramework menu — look for
   **Lab Monster Capture**.

## Capture a replay

- **One replay:** **Capture manual replays** is on by default. Open the
  replay in-game and play it through; the capture is saved automatically
  when the match ends. An already-captured replay is skipped unless
  **Overwrite captured** is on.
- **Batch:** favorite the replays you want, open **Replay > Favorites**
  in-game (the list scans automatically), press **Capture all pending**,
  then close the REFramework menu and let it run.
  Already-captured replays are skipped unless you turn on overwrite.
  By default it uses max speed and skips the pre-round and end demos.
  Rewinding during a capture discards that capture and stops the batch.

Captures are saved under `reframework/data/labmonster_capture/replays/`
as `replay_<ID>.json` (folder can be changed in the panel). Load that
folder in Lab Monster's Replay page.

Hitboxes are always recorded (per-frame collision bounds), which enables
whiff-reason breakdown in Lab Monster. Files are typically a few hundred
KB to about 1 MB per match.

## Training combos (testing)

**Training (testing)** tab is a function currently being tested.

## Notes

- One file per replay; comments, favorites, review, and video link you
  add in Lab Monster are written back into the same file. Re-capturing a
  replay overwrites that file, including anything saved in it.

## Credits

- [Offline Replay Vault](https://www.nexusmods.com/streetfighter6/mods/4070) by higorae — inspiration and
  reference for several capture mechanisms: frame-end capture hook,
  compact column encoding, and favorites batch key injection. This
  script is a ground-up implementation for Lab Monster's format, but
  it would not exist in this shape without that reference.
- [MMDK](https://github.com/alphazolam/MMDK) by alphaZomega and rkaganda's [sf6_replays_data](https://github.com/rkaganda/sf6_replays_data/tree/main) — reference for action-table access paths.
- [REFramework](https://github.com/praydog/REFramework) by praydog2 —
  the scripting platform this runs on.

---

## 日本語

ストリートファイター6のリプレイ再生を、1試合につき1つのJSONファイルに
記録するREFrameworkスクリプトです。記録したファイルは
[Lab Monster](https://github.com/blackinferno/LabMonsterSF6) の
Replayページで、タイムライン・フレームメーター・試合分析（確定反撃・
空振り・連携の隙）・コンボ一覧の確認やコメントの追加、AIレビュー用に出力できます。

**リプレイのみ対応。** 対戦中の記録は行いません。
Luaスクリプトのみで、実行ファイルはありません。

## インストール

1. SF6用に [REFramework](https://github.com/praydog/REFramework) を導入します。
2. `LabMonsterCapture.lua` をSF6フォルダ内の `reframework/autorun/` に
   コピーします。
3. ゲームを起動し、REFrameworkメニューの **Lab Monster Capture** を
   開きます。

## リプレイの記録

- **1試合だけ:** **Capture manual replays** は初期状態で有効です。
  ゲーム内でリプレイを最後まで再生すると、試合終了時に自動で保存されます。
  記録済みのリプレイは、**Overwrite captured** を有効にしない限り
  スキップされます。
- **まとめて記録:** 記録したいリプレイをお気に入りに入れ、ゲーム内の
  **リプレイ > お気に入り** を開くと一覧が自動で読み込まれます。
  **Capture all pending** を押したら、REFrameworkメニューを閉じて
  そのまま待ってください。記録済みのリプレイは上書き設定を有効にしな
  い限りスキップされます。初期設定では最大速度で再生し、ラウンド前と
  終了後のデモをスキップします。巻き戻しをするとその記録は破棄され、
  まとめて記録も停止します。

保存先は `reframework/data/labmonster_capture/replays/` の
`replay_<ID>.json` です（パネルで変更可能）。
Lab MonsterのReplayページでそのフォルダを読み込んでください。

当たり判定は常に記録されるため、Lab Monsterで空振りの理由
（距離不足／高度不一致など）が表示されます。
ファイルサイズは1試合あたり数百KB〜1MB程度です。

## トレーニングのコンボ記録（testing）

**Training (testing)** は、現在テスト中です。

## 注意

- 1試合につき1ファイルです。Lab Monsterで付けたコメント・お気に入り・
  レビュー・動画リンクは同じファイルに書き戻されます。再記録すると
  そのファイルは上書きされ、保存されていた内容も消えます。

## クレジット

- [Offline Replay Vault](https://www.nexusmods.com/streetfighter6/mods/4070) (higorae) — フレーム終了時の
  記録フック、コンパクトな列エンコード、お気に入り一括記録の
  キー入力など、いくつかの仕組みの参考・着想元です。本スクリプトは
  Lab Monsterの形式向けに一から実装したものですが、この参考なしには
  この形にはなりませんでした。
- [MMDK](https://github.com/alphazolam/MMDK) (alphaZomega)と[sf6_replays_data](https://github.com/rkaganda/sf6_replays_data/tree/main) (rkaganda) — アクションテーブルへの
  アクセス方法の参考です。SF6_Tools / rkaganda — アクション名の参考です。
- [REFramework](https://github.com/praydog/REFramework)（praydog2）—
  本スクリプトの動作基盤です。

