# arecom-audit-log

## English

This script is a FiveM server resource that stores `ox_inventory` operation logs in LTSV format.

## About en / ja

- `en/arecom-audit-log` and `ja/arecom-audit-log` use the same implementation logic.
- The main difference is comment language (English / Japanese).
- The `ja` side includes runtime-generated `logs/` files (`en` does not include them).

## Script Overview (Common for en / ja)

### `fxmanifest.lua`

- Resource manifest file.
- Load order is `config.lua` -> `server.js` -> `server.lua`.
- Declares `ox_inventory` as a dependency.

### `config.lua`

- Configuration file for logging behavior.
- `Debug`: enables debug output when set to `true`.
- `OriginTtlMs`: retention time (milliseconds) for temporary origin data stored by `buyItem` / `craftItem`.

### `server.lua`

- Registers `ox_inventory` hooks and builds log entries.
- Supported hooks:
- `swapItems`: item moves/transfers/drop-related actions
- `buyItem`: stores purchase origin temporarily (actual log is written in `createItem`)
- `craftItem`: stores craft origin temporarily (actual log is written in `createItem`)
- `createItem`: finalizes log output when an item is added
- Output format is LTSV (tab-separated `key:value` pairs).
- Delegates file writing to JavaScript via the `appendLine` export.

### `server.js`

- Handles log file writing.
- Uses buffered batch writes to reduce I/O overhead.
- Rotates files daily as `logs/inventory_YYYY-MM-DD.log`.
- Exports `appendLine`, called from `server.lua`.
- Forces flush of pending logs on resource stop.

## Output Path

- `logs/inventory_YYYY-MM-DD.log`

## Time and Date Source

- Log date/time uses the system clock of the machine running the server.

---

## Japanese

このスクリプトは`ox_inventory` の操作ログを LTSV 形式で保存する FiveM サーバーリソースです。

### en / ja について

- `en/arecom-audit-log` と `ja/arecom-audit-log` は実装ロジックは同一です。
- 主な違いはコメント言語（英語 / 日本語）です。
- `ja` 側には実行時に出力された `logs/` が含まれています（`en` には同梱なし）。

### スクリプト説明（en / ja 共通）

#### `fxmanifest.lua`

- リソースマニフェストです。
- 読み込み順は `config.lua` → `server.js` → `server.lua` です。
- 依存リソースとして `ox_inventory` を指定しています。

#### `config.lua`

- ログ機能の設定ファイルです。
- `Debug`: `true` のときデバッグ出力を有効化します。
- `OriginTtlMs`: `buyItem` / `craftItem` で一時保存した origin 情報の保持時間（ミリ秒）です。

#### `server.lua`

- `ox_inventory` のフックを登録してログエントリを生成します。
- 対応フック:
- `swapItems`: インベントリ間移動・受け渡し・ドロップ関連
- `buyItem`: 購入情報を一時保存（本体ログは `createItem` で出力）
- `craftItem`: クラフト情報を一時保存（本体ログは `createItem` で出力）
- `createItem`: アイテム追加時に最終ログを確定
- 出力フォーマットは LTSV です（タブ区切り `key:value`）。
- JavaScript 側の `appendLine` export を呼び出してファイル書き込みを委譲します。

#### `server.js`

- ログファイル書き込み担当です。
- バッファリングしてバッチ書き込みすることで I/O 負荷を抑えます。
- 日付ごとに `logs/inventory_YYYY-MM-DD.log` にローテーションします。
- `appendLine` を export し、`server.lua` から呼び出されます。
- リソース停止時に未フラッシュ分を強制書き込みします。

### 出力先

- `logs/inventory_YYYY-MM-DD.log`

### 時刻・日付の基準

- ログに使われる日付/時刻は、サーバーを実行しているマシンのシステム時刻を使用します。
