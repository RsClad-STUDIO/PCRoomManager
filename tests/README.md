# PCRoomManager ローカル疑似テスト

実機テスト前にオンライン更新とWindows Forms GUIをローカルで検証する補助環境です。

- GitHub Releasesへテスト用Releaseを公開しません。
- アプリ本体の更新元URLは変更しません。
- Fiddler ClassicのAutoResponderでGitHub APIの応答だけをローカルDockerへリダイレクトします。
- GUIテストは一時フォルダーへコピーしたアプリで実施します。
- GUIテストではリモート操作の確認ダイアログを「いいえ」で閉じるため、WOL・シャットダウン等のコマンドは実行しません。
- GitHub Actionsは使用しません。

## 1. 疑似Releaseサーバー

GUIスモークテスト（no-updateシナリオ）だけなら、Releaseパッケージの作成は不要です。

更新の正常系・ダウンロード異常系を試す場合は、リポジトリのルートでテスト用パッケージを作成します。

~~~powershell
.\Build-Release.ps1 -Version 0.0.1 -SigningKeyPath "$env:USERPROFILE\Documents\PCRoomManagerSigning\private-key.xml"
~~~

distフォルダーにZIPとSHA-256ファイルが作成されます。

### Docker起動：GUIテスト用（更新なし）

別のPowerShellで実行します。

~~~powershell
$env:MOCK_VERSION = "0.0.0"
$env:MOCK_SCENARIO = "no-update"
docker compose -f .\tests\mock-release\compose.yaml up --build
~~~

### Docker起動：更新正常系テスト用

~~~powershell
$env:MOCK_VERSION = "0.0.1"
$env:MOCK_SCENARIO = "normal"
docker compose -f .\tests\mock-release\compose.yaml up --build
~~~

起動確認:

~~~powershell
Invoke-RestMethod http://127.0.0.1:8080/healthz
~~~

停止はDockerを起動したターミナルでCtrl+C、または次のコマンドです。

~~~powershell
docker compose -f .\tests\mock-release\compose.yaml down
~~~

## 2. Fiddler Classic設定

1. Fiddler Classicを起動します。
2. Tools > Options > HTTPSを開きます。
3. Capture HTTPS CONNECTs と Decrypt HTTPS traffic を有効にします。
4. Fiddlerのルート証明書を信頼する確認が出た場合は、Fiddler自身が提示する証明書であることを確認してインストールします。
5. AutoResponderタブを開き、Enable rulesを有効にします。
6. 次のルールを追加します。

**Match**

~~~text
EXACT:https://api.github.com/repos/RsClad-STUDIO/PCRoomManager/releases/latest
~~~

**Action**

~~~text
*redir:http://127.0.0.1:8080/api/repos/RsClad-STUDIO/PCRoomManager/releases/latest
~~~

7. 未一致リクエストは通常どおり通す設定にします。

このルールはGitHub APIの最新Release要求だけをDockerへリダイレクトします。疑似APIが返すZIP・SHA-256のURLは127.0.0.1:8080なので、その後のダウンロードもDockerから行われます。

> HTTPS復号を有効にすると、Fiddlerは対象HTTPS通信を中継・復号します。テスト後は復号設定を元に戻してください。証明書エラーを一律無視する設定は有効にしないでください。

## 3. GUI操作テスト

Dockerをno-updateシナリオで起動し、FiddlerのAutoResponderルールを有効にしてから、リポジトリのルートで実行します。

~~~powershell
.\tests\Invoke-GuiSmokeTest.ps1
~~~

起動前にスクリプト自身がGitHub API URLへアクセスし、v0.0.0の疑似応答が返ることを確認します。差し替えが効いていない場合は、実GitHubへ接続する前にテストを中止します。

テストではアプリを%TEMP%配下へコピーし、専用のpc_list.jsonとconfig.jsonを使用します。元の設定ファイルは変更しません。

自動テスト項目:

- アプリ起動・メインウィンドウ表示
- 座席選択、全選択、全解除
- WOL、シャットダウン、再起動、サインアウトの共通確認ダイアログとキャンセル
- メッセージ入力と送信前キャンセル
- 先生用PC保護ダイアログとキャンセル
- PC追加、編集モード終了、テスト用pc_list.jsonの保存

すべてのリモート操作は実行前の確認画面でキャンセルします。GUI操作の自動化にはWindows UI Automationを使用します。

テスト用一時フォルダーを残す場合:

~~~powershell
.\tests\Invoke-GuiSmokeTest.ps1 -KeepTestData
~~~

## 4. 更新機能の疑似テストシナリオ

Dockerを停止し、環境変数を変更して再起動します。Fiddlerのルールは同じです。

| MOCK_SCENARIO | 再現する状態 | 期待結果 |
| --- | --- | --- |
| normal | 新バージョン・正常ZIP・正常ハッシュ | 更新確認が表示される |
| no-update | 現在と同じバージョン | 更新確認を表示しない |
| api-404 | APIが404 | 通常起動を継続 |
| api-500 | APIが500 | 通常起動を継続 |
| api-delay | API応答が7秒超遅延 | 更新確認をスキップ |
| invalid-json | JSON破損 | 更新確認をスキップ |
| invalid-tag | タグ形式不正 | 更新確認をスキップ |
| missing-assets | ZIP / SHA-256情報なし | 更新確認をスキップ |
| asset-404 | ダウンロード404 | 更新準備失敗を表示 |
| asset-500 | ダウンロード500 | 更新準備失敗を表示 |
| asset-delay | アセット応答が30秒超遅延 | ダウンロード失敗を表示 |
| asset-truncate | Content-Lengthより短い応答 | ダウンロード失敗を表示 |
| api-redirect | APIが許可外ホストへリダイレクト | 更新確認をスキップ |
| asset-redirect | アセットが許可外ホストへリダイレクト | ダウンロード失敗 |
| asset-oversize | ZIP応答が64 MiB上限超過 | ダウンロード失敗 |
| bad-hash | ZIPとSHA-256が不一致 | ハッシュ検証失敗 |
| bad-zip | ハッシュは一致するがZIP破損 | 展開失敗 |
| missing-manifest | マニフェストなし | パッケージ検証失敗 |
| missing-app | アプリ本体なし | パッケージ検証失敗 |
| manifest-version-mismatch | マニフェストの版が不一致 | パッケージ検証失敗 |
| manifest-hash-mismatch | マニフェスト改変（署名不一致） | 署名検証失敗 |
| signature-mismatch | 署名ファイル改変 | 署名検証失敗 |
| zip-traversal | ZIP内に親ディレクトリ参照を含む | 展開前に拒否 |
| duplicate-entry | ZIP内に重複ファイル名 | 展開前に拒否 |
| extra-entry | ZIP内に許可外ファイル | 展開前に拒否 |
| oversized-app | アプリ本体が8 MiB上限超過 | 展開前に拒否 |

例:

~~~powershell
$env:MOCK_VERSION = "0.0.1"
$env:MOCK_SCENARIO = "signature-mismatch"
docker compose -f .\tests\mock-release\compose.yaml up --build
~~~

シナリオ別の検証コマンド（疑似サーバー起動後、別のPowerShellで実行）:

~~~powershell
# APIリダイレクト拒否（302を期待）
.\tests\Test-UpdateDownload.ps1 -ExpectedApiStatusCode 302

# アセットの許可外リダイレクト・サイズ超過をダウンロード段階で拒否
.\tests\Test-UpdateDownload.ps1 -ExpectedTransportFailure

# ZIPパストラバーサル・重複・余分なエントリ・ファイルサイズ超過を展開前に拒否
.\tests\Test-UpdateDownload.ps1 -ExpectedPackageValidationFailure
~~~

シナリオ変更時は、起動中のコンテナを停止してから再起動してください。

## 5. Phase 3ロジック回帰テスト

外部操作を伴わない座席保存、先生用PC保護、Ping/ARP判定を自動検証します。

単独実行:

~~~powershell
.\tests\Test-Phase3Regression.ps1
~~~

既存の更新テストとまとめて実行:

~~~powershell
.\tests\Invoke-UpdateValidation.ps1
~~~

検証内容:

- アプリ本体の実関数をASTから抽出して実行（テスト専用の複製ロジックではありません）。
- ProtectEnabled=true/false、TeacherPCs、自PC保護の判定。
- Ping成功、ARP Reachable、有効MAC、Stale、ゼロMAC、Ping timeoutの分類。
- 一時フォルダー内でSave-PcListLayoutを実行し、pc_list.jsonの座標とconfig.jsonの保護設定を再読込して検証。
- 保存時の一時JSONファイルが残らないこと。

Windows PowerShell 5.1で実行してください。実ネットワークへのPing/Get-NetNeighbor、リモートPC操作、実アプリの置換・再起動は行いません。Get-NetNeighbor自体のOS依存動作とWinForms確認ダイアログは別途実機確認の対象です。

## 6. 座席編集・Undo回帰テスト

ドラッグ移動、移動Undo、削除Undoによる座席・先生用PC保護情報の復元を、実アプリを起動せずWinFormsコントロールで検証します。削除確認・削除処理の安全条件はアプリ本体のASTを検査します。

~~~powershell
.\tests\Test-SeatEditRegression.ps1
~~~

Windows PowerShell 5.1の対話デスクトップ環境で実行してください。テストは一時フォーム内のコントロールのみを操作し、実際のPC一覧・設定ファイル・ネットワーク・リモートPCには触れません。

## 7. 現時点で自動化していない確認

以下はGUI自動化または更新統合テストの次段階で確認します。

- 座席編集・Undo回帰テスト（`Test-SeatEditRegression.ps1`）は追加済みですが、ユーザー環境での実行結果は未確認です。
- 右クリックメニューからの実削除操作と確認ダイアログのGUI自動操作は未確認です。
- 更新確認で「はい」を選んだ後のUpdater起動・置換・再起動
- 更新後起動失敗時のロールバック
- Updaterの一時フォルダー後始末
- 30秒応答なし通知・結果不明状態
- 実際のネットワーク機器や管理対象PCに対するリモート操作

これらは未検証のまま完了扱いにしません。最後の実機テストで確認します。

## 8. 注意事項

- このテスト環境はローカルPC上での検証用です。Dockerの8080番ポートを外部公開しないでください。
- テスト用ZIPはBuild-Release.ps1で作成します。GitHub Releaseへの公開は不要です。
- FiddlerのHTTPS復号・AutoResponderはテスト対象の通信に限定して使用し、テスト後は無効化してください。
- GUIテストはWindows PowerShell 5.1の対話デスクトップ上で実行してください。ロック画面・リモートセッション切断中など、UI Automationが操作できない状態では実行できません。

## 9. 旧GUI更新受け入れハーネス（現行branchでは未対応）

この節の Invoke-PortableGuiUpdateAcceptance.ps1 は旧ブランチ・旧Build-Release引数を前提とする履歴上のハーネスです。現在の feature/updater-bootstrap-migration では実行しないでください。現行branchでの通常GUI起動確認には、次節の Invoke-PortableGuiStartupAcceptance.ps1 を使用します。

### 前提条件

- Windows PowerShell 5.1で実行します。
- Python 3の `python.exe` がPATHに必要です（Docker/Fiddlerは不要）。
- アプリとUpdaterに組み込まれた公開鍵に対応するRSA秘密鍵が必要です。既定値は `%USERPROFILE%\Documents\PCRoomManagerSigning\private-key.xml` です。
- `127.0.0.1:8080` が未使用である必要があります。
- Gitブランチは `fix/initial-issue-remediation`、作業ツリーはクリーンである必要があります。

### 実行

GitHubから既存ブランチをfast-forwardで同期した後、リポジトリのルートで実行します。

~~~powershell
git pull --ff-only
.\tests\Invoke-PortableGuiUpdateAcceptance.ps1
~~~

秘密鍵の場所が既定値と異なる場合:

~~~powershell
.\tests\Invoke-PortableGuiUpdateAcceptance.ps1 -SigningKeyPath "D:\path\to\private-key.xml"
~~~

### 試験内容と安全範囲

- 一意な `%LOCALAPPDATA%\PCRoomManager-GuiAcceptance-<GUID>` に初期版0.0.7・更新版0.0.8の署名済みManifest v2パッケージを作成します。
- テスト用アプリの更新API URLだけをループバックへ変更します。リポジトリのソース、既存の `dist`、実運用Runtime、USB配置は変更しません。
- モックサーバーは `127.0.0.1` のみにバインドします。既に8080番ポートを使用しているプロセスは停止しません。
- 空のPC一覧を使用し、WOL・シャットダウン・再起動・サインアウト等のリモート操作は行いません。
- GUIで更新確認の「はい」を選び、更新完了通知を確認してからテストアプリを通常終了します。
- 4つの管理対象ファイルのSHA-256、再起動プロセス、Updater完了ログ、更新前バックアップ、利用者データ・ログのセンチネルを確認します。
- 試験用ワークスペースとログは成功・失敗にかかわらず自動削除しません。結果確認後、不要であることを確認してから手動で削除してください。

失敗時は画面に表示されたWorkspaceのパスを保持し、`server.stdout.log`、`server.stderr.log`、アプリの `ログ\PCRoomManager.log` を確認してください。実機GUIの操作は利用者が行うため、このスクリプトの実行完了までは受け入れ試験PASSとは扱いません。

## 10. 現行branchのGUI通常起動・メインウィンドウ単独表示

現在のポータブル配置とBuild-Release.ps1が生成するVBSランチャーを使って通常起動を確認します。更新パッケージの作成や秘密鍵は不要です。

### 前提条件

- Windows PowerShell 5.1で実行します。
- Python 3の python.exe がPATHに必要です。
- 127.0.0.1:8080 が未使用である必要があります。既存プロセスは停止しません。
- Gitブランチは feature/updater-bootstrap-migration、追跡対象の作業ツリーはクリーンである必要があります。

### 実行

リポジトリのルートで実行します。

~~~powershell
.\tests\Invoke-PortableGuiStartupAcceptance.ps1
~~~

### 試験内容と安全範囲

- %LOCALAPPDATA%\PCRoomManager-GuiStartup-<GUID> に隔離Runtimeを作成します。
- アプリ本体、Recoveryスクリプト、PortableLayoutモジュールを一時コピーします。アプリコピーのRelease API URLだけを127.0.0.1:8080のno-updateモックへ変更します。
- Build-Release.ps1内のVBSランチャーテンプレートをそのまま抽出し、製品生成時と同じUTF-16 LE形式で配置します。
- モックサーバーは127.0.0.1のみにバインドします。Docker/Fiddlerや実GitHub APIは使用しません。
- 空のPC一覧を使用します。WOL、Ping対象PCへの操作、シャットダウン、再起動、サインアウトは実行しません。
- VBSをwscript.exeから非表示起動し、アプリプロセスに属する可視トップレベルウィンドウを列挙します。タイトル「PC教室 リモート管理」のウィンドウが1つだけ存在することを確認します。
- 目視確認後、表示されたGUIを通常の×で閉じてください。スクリプトがアプリ終了を確認して結果レポートを保存します。
- 既存のソース、dist、実運用Runtime、利用者データ、USB配置、GitHub Release/tagは変更しません。Workspaceは結果確認用に保持します。
- これはGUI通常起動の受け入れ試験であり、Updater置換・更新後再起動・実端末操作の試験ではありません。

## 5. Runtime別Mutex分離テスト

アプリは `PCRoomManager.ps1` のフルパスからSHA-256を生成し、Runtimeごとに異なる名前付きMutexを使用します。同じRuntimeの多重起動は拒否し、別Runtimeは独立して起動できます。

```powershell
.\tests\Invoke-UpdateValidation.ps1
```

この検証には、同一パスの排他、異なるパスの独立性、Mutex解放後の再取得を確認する `Test-InstanceMutexIsolation.ps1` が含まれます。Mutexの所有権はスレッド単位であるため、2つ目の取得試行と解放後の再取得は `Invoke-InstanceMutexProbe.ps1` を別PowerShellプロセスとして起動して検証します。同一プロセス・同一スレッドでの再取得を多重起動として誤判定しない構成です。
