# Lab Monster Capture

[English](#english) | [日本語](#日本語)

## English

A REFramework script for Street Fighter 6 that records replay playback
into a single JSON file per match, for review in
[Lab Monster](https://github.com/blackinferno/LabMonsterSF6)'s Replay page:
timeline, frame meter, match analysis (punishes, whiffs, blockstring
gaps), combo list, comments, and AI review export.

**Replay and training only.** It does not capture live matches.
Plain Lua script — no executable, no auto-updater.

## Install

1. Install [REFramework](https://github.com/praydog/REFramework) for SF6.
2. Copy `LabMonsterCapture.lua` into `reframework/autorun/` in your SF6
   folder.
3. Start the game and open the REFramework menu — look for
   **Lab Monster Capture**.

## Capture a replay

- **One replay:** **Capture manual replays** is on by default. Open the
  replay in-game and play it through; the capture is saved automatically
  when the match ends. An already-captured replay is skipped unless
  **Overwrite captured** is on.
- **Batch:** favorite the replays you want, open **Replay > Favorites**
  in-game (the list scans automatically), press **Capture all pending**,
  then close the REFramework menu (**Insert** by default) and let it run.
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

In the **Training (testing)** tab, start a session, perform combos, then
**Stop & save**. Saved under `labmonster_capture/combos/`. This feature
is still being tested; combo segmentation may not be perfect yet.

## Notes

- One file per replay; comments, favorites, review, and video link you
  add in Lab Monster are written back into the same file. Re-capturing a
  replay overwrites that file, including anything saved in it.
- After a game update, re-capture before trusting frame-data-derived
  labels; older captures are badged OBSOLETE in Lab Monster.
- The pre-round demo is skippable; the intro is not.

## Credits

- [REFramework](https://github.com/praydog/REFramework) by praydog —
  the scripting platform this runs on.
- Offline Replay Vault (`ReplayStateCapture.lua`) — inspiration and
  reference for several capture mechanisms: frame-end capture hook,
  compact column encoding, and favorites batch key injection. This
  script is a ground-up implementation for Lab Monster's format, but
  it would not exist in this shape without that reference.
- MMDK and rkaganda's `sf6_replays_data` — reference for action-table
  access paths. SF6_Tools / rkaganda — reference for action names.

Not affiliated with Capcom. Use at your own risk; back up your capture
folder before an overwrite batch, since recapture replaces old files.

---

## 日本語

ストリートファイター6のリプレイ再生を、1試合につき1つのJSONファイルに
記録するREFrameworkスクリプトです。記録したファイルは
[Lab Monster](https://github.com/blackinferno/LabMonsterSF6) の
Replayページで、タイムライン・フレームメーター・試合分析（確定反撃・
空振り・連携の隙）・コンボ一覧・コメント・AIレビューとして確認できます。

**リプレイとトレーニングのみ対応。** 対戦中の記録は行いません。
Luaスクリプトのみで、実行ファイルや自動アップデーターはありません。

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
  （初期設定では **Insert** キー）そのまま待ってください。記録済みの
  リプレイは上書き設定を有効にしない限りスキップされます。初期設定では
  最大速度で再生し、ラウンド前と終了後のデモをスキップします。
  巻き戻すとその記録は破棄され、まとめて記録も停止します。

保存先は `reframework/data/labmonster_capture/replays/` の
`replay_<ID>.json` です（パネルで変更可能）。
Lab MonsterのReplayページでそのフォルダを読み込んでください。

当たり判定は常に記録されるため、Lab Monsterで空振りの理由
（距離不足／高度不一致など）が表示されます。
ファイルサイズは1試合あたり数百KB〜約1MB程度です。

## トレーニングのコンボ記録（testing）

**Training (testing)** タブでセッションを開始し、コンボを行ってから
**Stop & save** で保存します。保存先は `labmonster_capture/combos/` です。
この機能はテスト中のため、コンボの区切りが正確でない場合があります。

## 注意

- 1試合につき1ファイルです。Lab Monsterで付けたコメント・お気に入り・
  レビュー・動画リンクは同じファイルに書き戻されます。再記録すると
  そのファイルは上書きされ、保存されていた内容も消えます。
- ゲームのアップデート後は、フレームデータ由来の表示を信頼する前に
  再記録してください。古い記録にはLab Monsterで OBSOLETE バッジが付きます。
- ラウンド前のデモはスキップできますが、イントロはスキップできません。

## クレジット

- [REFramework](https://github.com/praydog/REFramework)（praydog）—
  本スクリプトの動作基盤です。
- Offline Replay Vault（`ReplayStateCapture.lua`）— フレーム終了時の
  記録フック、コンパクトな列エンコード、お気に入り一括記録の
  キー入力など、いくつかの仕組みの参考・着想元です。本スクリプトは
  Lab Monsterの形式向けに一から実装したものですが、この参考なしには
  この形にはなりませんでした。
- MMDK および rkaganda の `sf6_replays_data` — アクションテーブルへの
  アクセス方法の参考です。SF6_Tools / rkaganda — アクション名の参考です。

Capcomとは無関係の非公式ツールです。自己責任でご使用ください。
上書き一括記録の前には、古いファイルが置き換わるため、記録フォルダの
バックアップをおすすめします。
