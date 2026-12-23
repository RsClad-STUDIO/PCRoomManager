# ベータ版公開準備・リリース判定

> この文書は開発用リポジトリ内の内部チェックリストです。ここに記載した手順の完了は、公開・配布の承認を意味しません。

## 1. 現在の状態（2026-12-23）

- 開発リポジトリ：`RsClad-STUDIO/PCRoomManager`（Private）
- 作業ブランチ：`fix/initial-issue-remediation`
- 確認HEAD：`dbb6ccdbfc3e739880072daa86489b19323bd1a2`
- GitHub Releases：0件（確認時点）
- Pull Requests：0件（確認時点）
- Channel Acceptance：ユーザー実行結果で全工程PASS
  - `0.0.5 Beta → 0.0.6 Beta`
  - `0.0.6 Beta → 0.0.7 Stable`
- Acceptance report：`ChannelAcceptance-20261223-170614.txt`
- 上記Acceptanceは隔離Mock APIを使った試験であり、公開配布・実際の公開GitHub Releasesからの更新を確認したものではない。

## 2. 公開前のブロッカー

### B0 — 配布先リポジトリと更新APIの確定

現行アプリとUpdaterは、更新先を `RsClad-STUDIO/PCRoomManager` に固定している。このリポジトリはPrivateであり、一般利用者が認証なしでRelease一覧・アセットを取得する公開配布先としては使用できない。

- アプリのRelease API URL：`PCRoomManager.ps1` の `RELEASE_API_URL`
- アプリ側のAPI／アセット許可リスト：同ファイルの更新確認処理
- Updater側のGitHubアセット許可リスト：`Update-Application.ps1`
- これらは同じ配布先へ整合させる必要がある。

**現時点の有力案：** 既存の `RsClad-STUDIO/PCRoomManager` 自体をPublic化し、同じリポジトリをソース公開とRelease配布に使用する。別リポジトリの新設は必須ではない。アプリ／Updaterの更新先も既にこのリポジトリを参照しているため、Public化だけで配布先URLを変えずに済む可能性が高い。

ただし、Public化は現在の既定ブランチだけでなく、存在する全ブランチ・タグ・コミット履歴・Issue等を公開する。2026-12-23の確認ではブランチは `main` と `fix/initial-issue-remediation` の2本で、既定ブランチは `main`。開発・Acceptance完了後のコードは `fix/initial-issue-remediation` 側にあり、`main` は古い基準コードのままBlob SHA `fd45da029d81308ebc9f1e929dc7784f8da3f839` を保持している。公開時にどのブランチを既定にするか、古い履歴・ブランチを含めて公開してよいかを先に判断する必要がある。

Public化の前に、全ブランチ・タグ・コミット履歴・Issue/PR・Actions設定やログ・添付ファイルを対象に、秘密鍵・トークン・個人情報・実PC台帳／ログ・非公開情報の混入を監査する。`.gitignore` は `config.json` と `pc_list.json` 等を除外しているが、これは現在の追跡状態を保証するだけで、過去のコミット履歴や他ブランチからの除外を保証しない。

既存リポジトリのPublic化、既定ブランチ変更、Release公開は外部公開・影響を伴うため、明示承認なしに実行しない。

### B0 — Acceptance用パッケージを公開しない

今回のAcceptance最終0.0.7 Runtimeは、テスト専用Loopback API URLを保持している。署名済みアプリのハッシュ整合性を維持するための試験用ビルドであり、一般配布に使用してはならない。

公開用パッケージは、配布先確定後の正規ソースから新規ビルドする。過去のSynthetic／Acceptance ZIPを流用しない。

### B1 — 公開用パッケージと実配信の未検証

- 公開用配布先からのRelease一覧取得、ZIP／SHA取得、署名検証、アプリ更新は未確認。
- 現在Releaseは存在しない。実際の公開Releaseを使った更新確認は未実施。
- 0.0.5〜0.0.7のAcceptance結果は更新経路の試験合格を示すが、公開配布の受け入れ完了を意味しない。

## 3. 現行自動更新の既知の制約・リスク

| 優先度 | 項目 | 現行動作・影響 | ベータでの扱い |
| --- | --- | --- | --- |
| 高 | 起動ヘルスチェック | 更新後アプリを起動し、3秒後にプロセスが生存しているか確認する。設定読込・必須初期化・メインフォーム表示の完了を確認する仕組みではない。 | 既知の制約として明示。更新後に画面・基本操作を確認する。 |
| 高 | ロールバック範囲 | 起動直後の終了を検出した場合に限り、旧 `PCRoomManager.ps1` を復元して起動を試みる。遅延クラッシュや起動後の機能不全は自動検出しない。 | 更新後の動作確認と手動復旧手順を案内する。 |
| 中 | バックアップ世代 | `PCRoomManager.ps1.previous` の1世代。次回更新時に既存バックアップを置き換える。 | 次回更新前に必要なバックアップを別の安全な場所へ保存するよう案内する。 |
| 中 | 更新対象 | 現行Updaterが置換するのは `PCRoomManager.ps1` のみ。Updater自身・複数ファイル一式の更新や完全トランザクションは未実装。 | READMEの対象範囲・制約を維持して説明する。 |
| 中 | Release API件数 | APIは `per_page=20` の1ページを取得する。ページネーションは実装されていない。 | Release数が増えた段階でページネーション要否を再評価する。 |
| 中 | 初回移行 | 署名検証機能を持たない旧版からは、オンライン更新だけで署名付き更新へ移行できない。 | 初回版は信頼できる手段で手動配置する。 |

追加の制約：
- 更新はユーザーが確認して選択した場合だけ実行される。強制自動更新ではない。
- ZIPのSHA-256は転送破損検出、署名済みManifestとアプリ／Updaterのハッシュ検証は真正性確認を担う。両者を混同しない。
- `pc_list.json`、`config.json`、背景画像、ログは現行Updaterの置換対象外。設定・台帳はアプリ配置フォルダー内、Logsはその1階層上にある。
- リモート操作は管理対象PCのWindows設定・権限・ネットワーク条件に依存する。Ping成功はすべての操作の成功を保証しない。
- シャットダウン／再起動は即時強制終了指定を使う。対象と影響を確認してから実行する。
- 先生用PC保護は確認ダイアログ方式であり、操作を完全に禁止するものではない。
- メッセージ送信は送信コマンドの終了までしか確認できず、相手側での表示・閲覧は確認できない。

## 4. 公開前チェックリスト

### 配布先決定・実装
- [ ] 既存 `RsClad-STUDIO/PCRoomManager` のPublic化を第一候補として、全ブランチ・タグ・履歴・Issue等の公開範囲を監査する。
- [ ] `main` と `fix/initial-issue-remediation` のどちらをPublic化後の既定ブランチにするか決定する。必要ならブランチ整理・履歴整理を別途計画する。
- [ ] 秘密情報・個人情報・実PC台帳／ログ・不要な内部情報が全公開対象に含まれないことを確認する。
- [ ] 既存リポジトリのPublic化と既定ブランチ変更について、個別に明示承認を得る。
- [ ] アプリのRelease API URLとアプリ／Updater両方の許可リストを同じ配布先へ変更する。
- [ ] Release選択テスト、URL許可テスト、Updaterアセット取得テストを更新する。
- [ ] READMEのReleaseリンク・問い合わせ先・配布手順を確定する。

### 品質・パッケージ
- [ ] Windows PowerShell 5.1 Parserを実行する。
- [ ] PSScriptAnalyzerを実行する。
- [ ] 既存の更新系・回帰テスト一式を実行する。GitHub Actionsは使用しない。
- [ ] 署名秘密鍵がアプリ／Updater内蔵公開鍵と一致することをBuild-Releaseで確認する。
- [ ] 新しい未使用バージョンを選び、`Build-Release.ps1 -Version <version> -Channel Beta -SigningKeyPath <local-key>` で新規生成する。
- [ ] ZIP、SHA-256、Manifest署名、アプリ／Updaterハッシュ、Version、Channel、ZIP内エントリを検証する。
- [ ] Acceptance専用Loopback URLが公開パッケージに含まれないことを確認する。
- [ ] クリーンな隔離Runtimeから公開配布先を模したAPI／アセット取得と更新を検証する。
- [ ] 更新後の通常起動、基本UI操作、設定・台帳・ログの保持を確認する。

### 公開直前
- [ ] README・ベータ利用手順・既知の制約・復旧手順を最終確認する。
- [ ] Release本文に変更点、既知の問題、必要環境、更新／初回導入方法を記載する。
- [ ] タグ `vX.Y.Z`、Manifest Version、ZIP名、SHAファイル名を一致させる。
- [ ] Beta ReleaseをPrereleaseとして作成し、ZIPと `.sha256` を添付する。
- [ ] 秘密鍵・秘密鍵XML・個人情報・実PCの台帳／ログがリポジトリやReleaseに含まれないことを確認する。
- [ ] 公開操作は別途明示承認を得てから行う。

## 5. Releaseパッケージ運用ルール

- バージョンは `X.Y.Z`、タグは `vX.Y.Z`。
- Betaは `-Channel Beta` でビルドし、GitHub ReleaseのPrereleaseを有効にする。
- Stableは `-Channel Stable` でビルドし、Prereleaseを無効にする。
- 各Releaseには `PCRoomManager-vX.Y.Z.zip` と同名ZIPの `.sha256` を両方添付する。
- 秘密鍵はローカル保管し、GitHub・ZIP・Releaseへアップロードしない。
- 既存バージョンのZIP／SHAを上書きしない。バージョンを再利用せず、新しい番号を選ぶ。
- 初回公開前に配布先リポジトリをアプリ／Updaterの許可リストと整合させる。

## 6. 次の実行単位

1. 既存リポジトリの全ブランチ・タグ・履歴・Issue等を対象に公開前監査を行う。
2. `main` と `fix/initial-issue-remediation` の役割を整理し、公開時の既定ブランチを決定する。
3. 既存リポジトリをPublic化するか最終判断し、明示承認を得る。別リポジトリ新設は必要性が確認された場合のみ再検討する。
4. 更新先URLが既存リポジトリと一致することを前提に、README・利用手順・既知の制約を確定する。
5. 正規ソースから新しいBetaパッケージを生成し、隔離環境で実配信を検証する。
6. 明示承認後にのみPublic化・既定ブランチ変更・タグ・Beta Releaseを実施する。

**現在の判定：公開保留。** Channel Acceptanceは合格しているが、公開配布先が未決定であり、現行更新APIはPrivate開発リポジトリを参照している。公開用パッケージも未生成。