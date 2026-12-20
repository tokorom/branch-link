# BranchLink CLI 仕様書

- 仕様バージョン: 0.1.22
- 更新日: 2026-12-20
- 状態: MVP設計案（未実装）

## 1. 目的

BranchLink は Git ブランチと GitHub Issue / Asana タスクを結びつけるローカルファーストの CLI である。Issue URL を起点に課題情報を取得し、ブランチ名の候補を生成し、既存または新規ブランチに紐づける。課題タイトル・本文を永続化し、後からキーワードでブランチを逆引きできるようにする。

本書では GitHub Issue と Asana タスクを総称して Issue と呼ぶ。

## 2. 要件と範囲

### 2.1 ユーザー指定の要件

- 正式コマンド名は `branchlink`。
- `create` は独立コマンドにせず、`link` に統合する。
- URL から Issue のタイトル・本文を取得し、ブランチ名候補を生成する。
- GitHub と Asana の非公開 Issue に認証済みの権限でアクセスする。
- 指定ディレクトリに Git リポジトリ別のデータを保存する。
- 保存ディレクトリ全体を通常の Git でバックアップできるようにする。
- 保存済みの課題内容をいつでも参照・検索できるようにする。
- 現在のブランチにキーと値の組を記録し、参照・削除できるようにする。
- MVP ではブラウザ拡張を実装しない。将来、ブラウザ拡張から CLI を呼び出せるようにする。

### 2.2 MVP の設計方針（提案）

- macOS を初期対象とし、Swift / Swift Argument Parser を採用する。
- Markdown と JSON を正本とし、データベースを必須としない。
- GitHub は `gh` の認証を再利用し、Asana は PAT を Keychain に保存する。
- ブランチ名生成は Apple Foundation Models を第一候補とし、利用できない場合は手動入力またはルールベースにフォールバックする。
- 読み取り操作は原則オフラインで完結する。
- 自動 Push は行わない。課題情報の保存・バックアップは組織の許可を前提とする。

### 2.3 MVP 対象外

ブラウザ拡張、Native Messaging ホスト、GUI、OAuth 独自実装、MCP Server、セマンティック検索、SQLite インデックス、自動バックグラウンド同期、専用バックアップコマンド、Worktree 自動作成、Jira 対応。既存 Worktree からの通常操作は MVP で考慮する。

## 3. CLI 共通規約

```text
branchlink <command> [arguments] [options]
```

`bl` はユーザーが任意に設定できるシェルエイリアスとし、正式な実行ファイル名ではない。

| オプション | 説明 |
|---|---|
| `--help`, `-h` | ヘルプ |
| `--version` | ビルド時に `Version.xcconfig` の `APP_VERSION` から取り込んだバージョンを表示（トップレベル） |
| `--repo <id-or-path>` | 対象リポジトリを明示。省略時は現在の Git リポジトリ |
| `--data-dir <path>` | 今回のみ保存先を上書き（`config --data-dir` は永続化） |
| `--json` | 構造化出力対応コマンドで JSON を出力 |
| `--no-interactive` | 対話を禁止。不足する入力があればエラー |
| `--offline` | ネットワーク通信を禁止 |
| `--quiet`, `-q` | 補助メッセージを抑制 |
| `--verbose`, `-v` | 診断情報を追加（秘密情報は出力しない）。`list` では Issue 本文も出力 |
| `--no-color` | 色を無効化 |

適用できないオプションはエラーとする。標準出力は結果、標準エラーは進捗・診断に使う。JSON モードは対話禁止とし、成功時は JSON オブジェクトを一つだけ出力する。TTY がない場合も対話禁止とする。

## 4. コマンド仕様

### 4.1 初回利用

事前の初期化は不要。既定の保存先は `~/.branchlink` とし、初回のデータ保存時に必要なディレクトリと管理ファイルを生成する。`link --dry-run` はこれらを生成しない。

旧 `init` コマンドは廃止する。旧コマンドで保存済みの設定とデータはそのまま利用できる。保存先の変更は `branchlink config --data-dir <path>` を使う。保存先を Git 管理する手順は §5.6 を参照。

### 4.2 `link` — メインコマンド

```sh
branchlink link <url> [options]
```

Issue を取得・保存し、ブランチに紐づける。対話モードで対象指定がない場合は、新規作成・現在のブランチ・既存ブランチの選択肢を提示する。

操作選択で入力せず Return を押すと、既定の `1`（新規作成）を選ぶ。候補選択で入力せず Return を押すと、既定の `1`（最初の候補）を選ぶ。既定の候補を選んだ場合も、候補番号を入力した場合も、`Edit the name or press Return to use: ` に続く入力欄に選んだ名前が入る。その場で編集でき、Return で入力欄の名前を確定する。名前を直接入力した場合はその名前を使う。候補がない場合はブランチ名を入力する。

| オプション | 説明 |
|---|---|
| `--branch`, `-b <name>` | 対象ブランチ名。`--create` 併用時は新規名 |
| `--create`, `-c` | 新規ブランチを作成 |
| `--base <ref>` | 新規ブランチの作成元。既定は現在の HEAD |
| `--prefix <prefix>` | `fix/` などの命名接頭辞 |
| `--candidates <n>` | 候補数。既定3 |
| `--no-ai` | AI 生成を無効化 |
| `--no-switch` | 新規作成後も現在のブランチを維持 |
| `--source <source>` | `auto`, `api`, `manual`, `cache` |
| `--title <text>` | 手動取得時のタイトル |
| `--body-file <path>` | 手動取得時の本文ファイル |
| `--stdin` | 標準入力から Issue JSON を取得 |
| `--comments` | コメントも取得・保存 |
| `--replace` | 対象ブランチの既存の紐づけを置換（要確認） |
| `--yes` | 明示した操作の確認を省略。候補生成時は最初の有効候補を採用 |
| `--dry-run` | 取得・候補生成・計画表示のみ。Git や管理データを変更しない |

例:

```sh
branchlink link https://github.com/example/app/issues/123 --create
branchlink link https://app.asana.com/0/123/456 --branch fix/video
branchlink link https://github.com/example/app/issues/123 --create --branch fix/123-video --base develop --no-switch
branchlink link https://github.com/example/app/issues/123 --source manual --stdin --branch fix/video --no-interactive --json
```

動作規約:

1. URL を検証し、プロバイダを判定する。
2. 対象リポジトリを解決し、Issue を取得する。
3. 対象ブランチを決定する。新規作成の場合のみ名前候補を生成する（名前指定済みなら不要）。
4. `git check-ref-format --branch` と既存 ref の確認を行う。作成元と作業ツリーの状態も検証する。
5. 操作計画を確定し、必要な Git 操作を行う。
6. Issue スナップショットと紐づけを保存する。
7. 結果を表示する。

非対話時は `--create` なしで新規作成しない。対象ブランチ省略時は現在のブランチ。新規作成時は `--branch` または `--yes` が必要。既存ブランチ名との衝突時はエラー。既存ブランチへの link は切り替えを行わない。同一紐づけの再登録は重複を作らない。1ブランチ対複数 Issue、1 Issue 対複数ブランチを許容する。`--base` 等の作成専用オプションは `--create` が必要。`--source manual` はタイトルと本文を要求し、`--stdin` と個別入力は排他的。`--offline` では manual/cache のみ利用可能とする。

### 4.3 `unlink`

```sh
branchlink unlink <url> [--branch <name>]
branchlink unlink --all [--branch <name>]
```

紐づけのみ解除し、Issue スナップショットと Git ブランチは削除しない。`--all` は対象ブランチの全紐づけを解除する。`--yes` で確認を省略できる。非対話で破壊的な一括操作には `--yes` を要求する。

### 4.4 `show`

```sh
branchlink show [--branch <name> | --last-branch] [--format text|json|markdown | --custom <format>]
```

保存済みの Issue を表示する。既定は現在のブランチ。複数 Issue があればすべて表示する。
`text`（既定）と `markdown` では、先頭に `Branch: <name>` を 1 行表示してから Issue を出力する。`json` では `result.branch` に対象ブランチ名を含める。フィールド限定オプションは指定した値のみを出力する。

| オプション | 説明 |
|---|---|
| `--last-branch` | 現在のブランチに最後にマージされたブランチの保存済み Issue を表示する |
| `--url` | URL のみ |
| `--title` | タイトルのみ |
| `--body` | 本文のみ |
| `--comments` | コメントを含める |
| `--path` | 保存ファイルのパス |
| `--format <format>` | text / json / markdown |
| `--custom <format>` | テンプレートを使って Issue ごとの表示内容を指定する |

フィールド限定オプションは相互排他。`--json` は `--format json` の別名。暗黙のネットワーク取得は行わない。

`--last-branch` は `--branch` と排他で、ローカルの作業ツリーが必要。現在のブランチの第1親の履歴をたどり、Git のマージ操作の reflog（fast-forward を含む）または最新のマージコミットの既定形式の件名（GitHub の PR マージを含む）からマージ元のブランチ名を取得する。ブランチ削除後も保存済み Issue を参照できる。ブランチ名を特定できない場合や紐づけがない場合は終了コード 4。squash や rebase で取り込んだブランチは検出の対象外。

`--custom` は `--branch` または `--last-branch` と併用できる。`--format`、`--json`、`--url`、`--title`、`--body`、`--path`、`--comments` との併用はエラー。テンプレートを Issue ごとに展開し、結果を改行で区切って末尾にも改行を付ける。

| プレースホルダー | 展開する値 |
|---|---|
| `{{branch}}` | 対象ブランチ名 |
| `{{title}}` | Issue のタイトル |
| `{{body}}` | Issue の本文 |
| `{{url}}` | Issue の URL |
| `{{meta:key}}` | Issue の紐づけが保存されているブランチの付加情報。`{{meta:version}}` は `version` の値 |
| `{{nl}}` | 改行（LF）1文字 |

指定したメタデータのキーが存在しない場合は空文字列に展開する。未知のプレースホルダーはそのまま出力する。展開された値に含まれるプレースホルダーは再展開しない。
テンプレートが `-` で始まる場合は `--custom='- {{title}}'` のように `=` で指定する。

```sh
branchlink show --custom 'たとえばタイトルは => {{title}}'
branchlink show --last-branch --custom '{{branch}} {{meta:version}} {{title}}{{nl}}{{url}}'
```

### 4.5 `open`

```sh
branchlink open [--branch <name> | --last-branch] [--all] [--copy|--local]
branchlink open --last-branch
```

元 Issue を既定ブラウザで開く。`--copy` は `copy` コマンドと同じ動作で、`--local` は保存 Markdown を開く。複数 Issue がある場合は対話で選択し、`--all` で全件対象とする。非対話で選択が曖昧ならエラー。`--copy` と `--local` は排他。

`--last-branch` は `show --last-branch` と同じ方法で直近のマージ元ブランチを特定し、ブランチ削除後も保存済み Issue を開ける。`--branch` とは排他で、`--all`、`--copy`、`--local` と併用できる。マージ元を特定できない場合や保存済み Issue がない場合は終了コード 4。

### 4.6 `search`

```sh
branchlink search "字幕"
branchlink search "AirPlay 字幕" --all-repos
branchlink search --fzf "字幕"
```

タイトル・本文・保存済みコメント・ブランチ名をローカル検索する。既定は現在のリポジトリ、過去の削除済みブランチも含める。

| オプション | 説明 |
|---|---|
| `--all-repos` | 全リポジトリ横断検索 |
| `--provider <name>` | github / asana |
| `--field <field>` | title / body / comments / branch（繰り返し可） |
| `--status <status>` | open / closed / unknown（保存時点） |
| `--active` | 現存するローカルブランチに限定 |
| `--or` | 複数語の OR 検索（既定 AND） |
| `--regex` | 正規表現検索（入力全体を1パターンとする） |
| `--fzf` | 保存済みの紐づけを fzf で対話的に絞り込む。検索語は省略可。指定時は fzf の初期入力 |
| `--limit <n>` | 最大件数 |
| `--format <format>` | text / json |

通常検索は Unicode の部分一致、大文字小文字を区別しない。空白で分割した語を AND 条件とする。日本語検索を必須とする。結果にはリポジトリ、ブランチ、タイトル、URL、該当箇所、取得日時を含める。`--repo` と `--all-repos` は排他。結果なしは正常終了。

対話モードの通常検索では、検索結果が 1 件ならその項目を対象とし、複数なら番号で 1 件を選ぶ。同じブランチに紐づく複数の Issue も、それぞれ検索結果から選べる。通常検索と `--fzf` は、項目確定後に同じ番号メニューを表示する。

- ブランチに切り替える。対象リポジトリに現存するローカルブランチが対象で、`switch` と同じ Git 操作を行う。`--all-repos` ではこの項目を表示しない。
- 選んだ Issue の保存内容を `show` の Issue 本体と同じテキスト形式で表示する。
- 選んだ Issue の URL をクリップボードにコピーする。
- 選んだ Issue を既定ブラウザで開く。
- キャンセルする。

アクションを入力せず Return を押すと、切り替え可能な場合は対象ブランチに切り替える。切り替えの項目がない場合はキャンセルして正常終了する。

JSON 出力や `--no-interactive` などの非対話モードでは、検索結果の表示のみを行う。

`--fzf` は `list --verbose` のテキスト形式を候補に使う。リポジトリ、ブランチ、プロバイダ、Issue の状態、最大件数の指定は候補を作る時点で適用する。Enter で選んだ 1 件を表示し、アクションの選択に進む。候補や一致がなければ正常終了し、fzf をキャンセルした場合は終了コード 130 を返す。PATH 上に fzf がなければ標準エラーに警告を表示して正常終了する。fzf の実行には端末が必要で、JSON 出力、`--no-interactive`、`--field`、`--or`、`--regex` との併用はエラーとする。選択結果の形式を固定するため、`FZF_DEFAULT_OPTS` と `FZF_DEFAULT_OPTS_FILE` は適用しない。

### 4.7 `list`

```sh
branchlink list [--all-repos] [--active|--missing] [--format text|json] [--verbose]
```

登録済みの紐づけ一覧を表示する。`--active` は現存ブランチ、`--missing` は存在しないことを確認できたブランチに限定する。ローカル Clone がない場合は状態 unknown とする。`--sort <created|updated|branch|title>`、`--limit <n>` をサポートする。

`--verbose`（`-v`）は保存済みの Issue 本文を追加する。テキストではタイトルと本文の空白・改行をスペースにまとめ、本文を行末の列に出力する。JSON では各項目の `body` に本文を格納する。

### 4.8 `switch`

```sh
branchlink switch "字幕"
branchlink switch --branch fix/123-video
branchlink switch --url https://github.com/example/app/issues/123
branchlink switch --last-branch
```

検索結果から現在のリポジトリ内の既存ブランチを選び、`git switch` する。引数省略時は対話選択。`--yes` は結果が一意の場合のみ自動選択する。非対話時は一意な明示指定または `--yes` が必要。削除済みブランチの再作成、強制切替、stash の自動実行はしない。他の Worktree で checkout 済みの場合はそのパスを案内する。別リポジトリへの移動は MVP 対象外。

`--last-branch` は `show --last-branch` と同じ方法で直近のマージ元ブランチを特定し、現存するローカルブランチに切り替える。Issue の紐づけなしでも使え、非対話時も `--yes` は不要。検索語、`--branch`、`--url` とは排他。マージ元を特定できない場合やローカルブランチが削除済みの場合は終了コード 4。

### 4.9 `sync`

```sh
branchlink sync [--branch <name>|--all|--all-repos] [--comments] [--dry-run]
```

保存済み Issue を再取得する。既定は現在のブランチに紐づく Issue。`--all` は現在のリポジトリ、`--all-repos` は全件。`--provider <name>` で絞り込み可能。取得失敗時は既存データを維持し、失敗を報告する。コメント未取得時に既存コメントを消さない。Git ブランチや開発メモを変更しない。

### 4.10 `edit`

```sh
branchlink edit [--branch <name>] [--editor <command>]
```

保存済み Markdown を `$VISUAL` / `$EDITOR` または指定エディタで編集する。複数 Issue は対話選択。メタデータの整合性を検証し、無効な変更は正本に反映しない。Issue サービス側には書き戻さない。次回 sync で取得元のタイトル・本文は更新されるが、開発メモは保持する。

### 4.11 `repo`

| サブコマンド | 説明 |
|---|---|
| `repo add <path>` | ローカル Git リポジトリを登録 |
| `repo list` | 登録一覧 |
| `repo show` | 現在または指定リポジトリの情報 |
| `repo locate <id>` | ローカル Clone のパスを表示 |
| `repo remove <id>` | ローカルパス登録のみ解除。正本は保持 |

初回 link 時に自動登録する。複数 Clone の場合は現在のパスを優先し、曖昧なら明示指定を要求する。

### 4.12 `config`

```sh
branchlink config --data-dir ~/Developer/BranchLinkData
branchlink config list
branchlink config get storage.path
branchlink config set storage.path ~/Developer/BranchLinkData
branchlink config set branch.base develop --local
```

`--local` はリポジトリ固有設定、`--global` は端末の設定（既定）。優先順位は CLI 引数 > リポジトリ設定 > 端末設定 > 組み込み既定値。秘密情報は設定コマンドで表示・保存しない。

`config --data-dir <path>` は `config set storage.path <path>` と同じ端末設定を保存する。相対パスは実行時のディレクトリを基準に絶対パスに変換する。設定変更時は保存先の作成・既存データの移動を行わない。既存の保存先を指定すれば、保存済みのデータを再利用できる。各データ操作で指定した `--data-dir` はその実行時のみ有効。

| キー | 既定値 |
|---|---|
| storage.path | `~/.branchlink` |
| branch.base | HEAD |
| branch.language | en |
| branch.maxLength | 60 |
| branch.candidates | 3 |
| branch.includeIssueId | true |
| branch.prefixes | feature,fix,refactor,chore |
| branch.autoSwitch | true |
| issue.fetchComments | false |
| ai.provider | apple（利用不可時フォールバック） |

### 4.13 `auth`

| サブコマンド | 説明 |
|---|---|
| `auth login github` | `gh auth login` を案内・実行 |
| `auth login asana` | PAT を非表示入力し Keychain に保存 |
| `auth logout asana` | BranchLink の PAT を削除 |
| `auth status` | 認証状態を確認（トークン非表示） |
| `auth test <url>` | 課題の読み取り権限を確認 |

GitHub のログアウトは他ツールにも影響するため MVP では `gh auth logout` を案内するのみ。Asana の logout はローカル保存の削除であり、サーバー側のトークン失効ではない。

### 4.14 `copy`

```sh
branchlink copy [--branch <name>] [--all]
```

現在のブランチに紐づく保存済み Issue の URL をクリップボードにコピーする。`--branch` で対象ブランチを指定できる。複数 Issue がある場合は対話で1件を選び、`--all` で全件の URL を改行区切りでコピーする。非対話で選択が曖昧な場合や、紐づく Issue がない場合はエラー。ネットワーク通信は行わず、`--offline` も指定できる。

成功時はコピーした URL を標準出力に表示する。`--json` の場合は `result` に URL の配列を返す。

### 4.15 `commit`

```sh
branchlink commit [--title | --fm] [--regenerate | --last-commit | --commit <ref>] [--show] [--copy] [--branch <name> | --last-branch [--max-count <N>]] [--repo <id-or-path>] [--data-dir <path>]
```

既定の対象はローカル Git リポジトリで現在チェックアウトしているブランチ。既定の生成方式は `--title`。新規コミットを作る場合は、選択した方式の保存済みメッセージを再利用し、なければ生成・保存する。そのメッセージを一時ファイルに書き、`git commit --edit --file <一時ファイル>` を実行する。Git に設定されたエディタ、フック、キャンセル処理を使用する。branchlink はファイルを自動でステージングしない。一時ファイルは処理完了後に削除する。コミットに成功した場合は Git が記録した最終メッセージを保存し、失敗・キャンセル時は直前の保存内容を保持する。

| オプション | 説明 |
|---|---|
| `--title` | 1 行目に Issue のタイトル、2 行目に空行、3 行目に URL を置く。AI は使わない（既定） |
| `--fm` | Apple Foundation Models でコミットメッセージを生成する |
| `--regenerate` | 選択した方式で再生成し、生成・検証・保存が成功した場合に既存のメッセージを置き換える |
| `--show` | 保存済みメッセージだけを標準出力に表示する |
| `--copy` | 保存済みメッセージを改行ごと現在の Mac のクリップボードにコピーする |
| `--branch <name>` | 指定したブランチを対象にする |
| `--last-branch` | 直近のマージ元ブランチを対象にする |
| `-n <N>`, `--max-count <N>` | `--show --last-branch` で対象にするマージ元ブランチ数の上限（正の整数、既定は 1） |
| `--last-commit` | 対象ブランチの最新コミットのメッセージを登録する |
| `--commit <ref>` | 指定した Git リビジョンのコミットメッセージを登録する |

`--title` と `--fm` は排他。`--show` または `--copy` があればエディタを起動せず、コミットもしない。両方指定した場合は同じメッセージを表示・コピーする。`--regenerate` の併用時は 1 回だけ生成・保存してから表示・コピーする。保存済みメッセージの表示・コピーだけならステージング済みの変更は不要で、選択した方式にメッセージがなければエラーとする。保存済みメッセージの再利用に Foundation Models は不要。

`--branch` と `--last-branch` は排他。表示・コピー、再生成、または既存コミットの登録で指定できる。`show --last-branch` と同じ方法で直近のマージ元を特定し、ブランチ削除後も選択した方式の保存済みメッセージを参照・再生成できる。マージ元を特定できない場合や、表示・コピーする保存済みメッセージがない場合は終了コード 4。

`--show --last-branch -n N` で複数件を指定すると、第1親の履歴から特定できた異なるマージ元ブランチを新しい順に最大 N 件選ぶ。同名のブランチは直近の 1 件だけを数える。選択した方式の保存済みメッセージがないブランチも件数に含め、表示は省略する。メッセージは空行で区切り、1 件も表示できない場合は終了コード 4。`--copy` を併用すると同じ内容をコピーする。件数指定には `--show --last-branch` が必要で、`--regenerate`、`--last-commit`、`--commit` とは併用できない。

ステージング済みの変更がない場合（未ステージの変更のみの場合を含む）、`branchlink commit` は Git エディタを開かず、コミットも作らない。選択した方式のメッセージが未登録なら生成して保存する。登録済みなら再生成するか確認し、Enter または Yes で再生成して保存し、No で既存のメッセージを保持して正常終了する。確認が必要なときに TTY がなければ上書きせず、終了コード 2 で `--regenerate` を案内する。`--regenerate` を指定すると確認を省略する。

`--regenerate` は、表示・コピーを指定せず、対象が現在のブランチでステージング済みの変更がある場合、通常どおり Git エディタを開いてコミットする。現在のブランチでステージング済みの変更がない場合は、未ステージの変更があっても、保存済みメッセージのみ上書きする。`--last-branch` や現在と異なるブランチ名を指定した場合も、ブランチの切り替えや Git コミットを行わず、対象ブランチの保存済みメッセージのみ上書きする。

`--last-commit` と `--commit` は排他で、どちらも `--regenerate` と併用できない。既存コミットの件名と本文を読み取り、対象ブランチの選択した方式（既定は `--title`）の保存先に上書きする。Issue の紐づけ、ステージング、AI は不要で、新しい Git コミットは作らない。必要に応じてブランチの保存レコードを作成する。`--show` または `--copy` を併用すると、登録後にメッセージを表示またはコピーする。

`--last-branch --last-commit` はマージ時点のマージ元コミット（通常のマージでは第2親、fast-forward ではマージ直後のコミット）を使い、マージ元ブランチの削除後も登録できる。`--commit <ref>` のリビジョンは対象ブランチの指定とは独立して解決する。指定したリビジョンがコミットを指さない場合は終了コード 4。

```sh
branchlink commit --show --last-branch
branchlink commit --show --last-branch -n 2
branchlink commit --last-branch --regenerate
branchlink commit --branch feature/example --regenerate
branchlink commit --last-commit
branchlink commit --last-branch --last-commit
branchlink commit --branch feature/example --commit HEAD~1
```

エディタの起動可否は Git が端末とエディタの設定に従って判断する。`--copy` でコピーした内容は Universal Clipboard で他のデバイスへ共有しない。

`--title` で複数行の Issue タイトルを使う場合は、各行の前後の空白を除き、空行を除いたうえで半角スペースで 1 行にまとめる。`--fm` は紐づく保存済み Issue のタイトル・本文を背景情報とし、`git diff --cached` の差分を Apple Foundation Models のオンデバイスモデルで要約する。現在のブランチにステージング済みの変更がない状態で生成・再生成する場合や、別のブランチを対象に再生成する場合は、対象ブランチの最新コミットの差分を使う。`--last-branch` ではマージ時点のマージ元コミットを、削除済みブランチの名前を指定した場合は保存済みの最終確認時点のコミットを使う。マージコミットの差分は第1親を基準とし、差分が空の場合は Issue のタイトルをもとに件名を生成する。Issue や差分は外部 AI サービスに送信しない。`--fm` の生成結果は検証し、1 行目に変更の要約、2 行目に空行、3 行目に保存済み Issue の URL、4〜6 行目に任意の詳細（最大 3 行）を置く。どちらの方式も URL は branchlink が挿入する。生成時の形式制限は、エディタや Git フックで変更したメッセージには適用しない。

保存済みの `--title` メッセージが旧形式と同じく件名と Issue URL の 2 行だけの場合は、再利用時に空行を補う。表示・コピーのみでは保存ファイルを書き換えず、コミット成功時に Git が記録したメッセージを保存する。

Git コミットにはステージング済みの変更が必要。Git 作業ツリーや対象ブランチを特定できない場合、生成時に紐づけがない場合、モデルを利用できない場合、生成・読込・保存・コピー・Git 操作に失敗した場合は標準エラーに診断を出す。複数 Issue の URL の扱いが決まるまでは、紐づけが複数あるブランチでの生成をエラーとする。既存メッセージは利用できる。Git がコミットに成功し、最終メッセージの読み取りまたは保存が失敗した場合は終了コード 8 を返す。

### 4.16 `meta`

既定では、現在チェックアウトしているブランチの付加情報を操作する。Issue の紐づけは不要。`--repo <id-or-path>` で対象のローカルリポジトリを、`--data-dir <path>` で保存先を指定できる。ネットワーク通信や対話入力は不要。

| コマンド | 説明 |
|---|---|
| `branchlink meta <key> <value>` | 値を設定・上書き |
| `branchlink meta <key>` | 値だけを標準出力に表示 |
| `branchlink meta --list` | 全件をキー順に `key=value` 形式で表示 |
| `branchlink meta --unset <key>` | 指定したキーを削除 |
| `branchlink meta --json` | 全件を JSON オブジェクトの `result` にキーと文字列値の組として出力 |
| `branchlink meta --clear` | 対象ブランチの付加情報をすべて削除 |

すべての操作で `--last-branch` を指定できる。`show --last-branch` と同じ方法で直近のマージ元を特定し、ブランチ削除後もその付加情報を設定・取得・一覧表示・削除できる。マージ元を特定できない場合は終了コード 4。

操作の併用はエラー。キーは大文字・小文字を区別し、空文字列、`=`、改行・制御文字を含むキーはエラー。値は文字列で、空文字列も設定できる。複数行の値を機械処理するときは `--json` を使う。取得または単一キーの削除でキーが存在しない場合は終了コード 4 を返す。空の一覧はテキストでは出力なし、JSON では `result: {}` を返す。設定・削除の成功時は出力なし。`--clear` は空の場合も成功する。

```sh
branchlink meta review.owner "山田 太郎"
branchlink meta review.owner
branchlink meta --json
branchlink meta --last-branch version 1.2.3
branchlink meta --last-branch version
branchlink meta --last-branch --list
branchlink meta --last-branch --clear
```

最初の設定時に、必要に応じて対象ブランチのレコードを作成する。初回設定には対象ブランチのコミットが必要。`--last-branch` の対象ブランチが削除済みの場合は、マージされた時点のコミットを使う。detached HEAD や、保存済みのブランチレコードを一意に照合できない場合はエラーとする。削除操作の対象は付加情報のみ。

### 4.17 `codex`

```text
branchlink codex open
branchlink codex new [--prompt [<text>]]
```

現在の作業ディレクトリを `path` に指定し、macOS の `open` で Codex を開く。`open` は `codex://threads/?path=<path>`、`new` は `codex://threads/new?path=<path>` を使う。

`new` で `--prompt` を指定した場合のみ `&prompt=<text>` を追加する。値を省略すると現在のブランチの `branchlink show` のテキスト（出力時の末尾改行を除く）を使う。取得に失敗した場合は Codex を開かず `show` と同じエラーを返す。明示したテキストを使う場合や `--prompt` がない場合は Git リポジトリも Issue の紐づけも不要。

`path` と `prompt` はそれぞれ URL クエリ値としてエスケープし、URL 全体を 1 引数で渡す。`open` の実行失敗は終了コード 1。

## 5. データ永続化

### 5.1 ディレクトリ構造

```text
~/.branchlink/                 # 既定の保存先。変更や独立した Git 管理が可能
  manifest.json                # schemaVersion
  repositories/
    github.com--example--app--<hash>/
      repository.json          # リポジトリ識別情報・共有設定
      branches/
        <branch-record-uuid>.json
        <branch-record-uuid>.commit-title.txt  # --title の保存済みメッセージ（UTF-8）
        <branch-record-uuid>.commit.txt        # --fm の保存済みメッセージ（UTF-8、従来と同じパス）
      issues/
        <issue-key-hash>.md
```

端末固有の保存先設定と Clone パス対応表は `~/Library/Application Support/BranchLink/` に置く。認証情報は Keychain。正本には絶対パス、認証トークン、Cookie、キャッシュを含めない。

ブランチと Issue の多対多関係を扱うため、Issue 本文はブランチ別に重複保存せず、リポジトリ内で分離する。これは従来のブランチ別 Markdown 案を拡張した設計提案である。

### 5.2 リポジトリ識別

`git rev-parse --show-toplevel` と Git common dir を利用し、Worktree を同一リポジトリとして扱う。既定は origin の remote URL を正規化して識別する。HTTPS と SSH の同等 URL を統合し、末尾 `.git` を除去する。ホスト名は小文字化するがパスの大文字小文字は勝手に変更しない。資格情報は除去する。remote がない場合は明示的な UUID を割り当て、別端末での対応付けを可能にする。複数 remote や URL 変更時は自動統合せず確認する。

### 5.3 repository.json の例

```json
{
  "schemaVersion": 1,
  "id": "github.com/example/app",
  "name": "app",
  "remoteURL": "https://github.com/example/app.git",
  "settings": {"branch.base": "develop"}
}
```

### 5.4 ブランチレコードの例

```json
{
  "schemaVersion": 1,
  "id": "550e8400-e29b-41d4-a716-446655440000",
  "name": "fix/123-airplay-subtitle",
  "baseRef": "develop",
  "lastKnownCommit": null,
  "issueKeys": ["github:github.com/example/app:123"],
  "metadata": {"review.owner": "山田 太郎"},
  "createdAt": "2026-12-08T08:00:00Z",
  "updatedAt": "2026-12-08T08:00:00Z",
  "missingSince": null
}
```

ファイル名には UUID を使い、スラッシュを含むブランチ名や同名再作成による衝突を避ける。Git 外部操作によるリネームや同名再作成は完全には追跡できないため、曖昧な場合は既存レコードを上書きせずユーザーに確認する。ブランチ削除後もレコードを保持する。コミットハッシュは復元を保証しない。

`metadata` はキーと文字列値の組を保存する省略可能なフィールド。既存レコードでフィールドがなければ空として扱う。付加情報のみを持つレコードでは `issueKeys` は空配列になる。

### 5.5 Issue Markdown の例

```markdown
---
schemaVersion: 1
key: "github:github.com/example/app:123"
provider: github
issueId: "123"
url: "https://github.com/example/app/issues/123"
title: "AirPlay時に字幕が表示されてしまう"
status: open
labels: [bug, iOS]
fetchedAt: "2026-12-08T08:00:00Z"
source: api
---

## Issue本文

外部再生時の字幕表示を修正する。

## コメント

未取得。

## 開発メモ

HDMI接続時も確認する。
```

UTF-8、LF、日時は UTC ISO 8601。YAML は安全なパーサーを使用する。本文内の見出しや区切り文字が管理セクションと衝突しないよう、実装時に明確なエスケープ・区切り規約を定義し、往復テストを行う。Issue key は GitHub ではホスト・owner/repo・番号、Asana ではタスク GID を使用する。URL のクエリ・フラグメントを識別子に含めない。タイトル・本文は取得時点のスナップショットであり最新性を保証しない。

### 5.6 整合性とバックアップ

- 一時ファイルと atomic rename を使用する。複数ファイル更新はロックと回復可能なジャーナルを利用する。
- Git 操作とファイル更新を完全な単一トランザクションにはできない。途中失敗時は変更済み状態と復旧手順を明示し、ユーザーの作業を勝手に削除しない。
- スキーマバージョンを持ち、未知の新しいバージョンは書き換えない。
- Git の merge conflict があるファイルを上書きしない。
- 保存先を別途 Git 管理する。MVP では自動 commit / push / pull を行わない。

```sh
cd ~/.branchlink
git init
git add .
git commit -m "Save BranchLink snapshots"
```

非公開 Issue の内容は Git 履歴にも残る。外部バックアップは組織の許可と適切なアクセス制御が必要である。削除要求への対応には Git 履歴も考慮する。

## 6. Issue 取得・認証

### GitHub

`gh auth login` で既存認証を利用する。`gh issue view <url> --json number,title,body,labels,state,url,updatedAt` を引数配列で実行する。コメント取得時のみ `comments` を追加する。gh 未導入・未認証・権限不足を区別する。GitHub Enterprise は将来の検証対象とする。

### Asana

PAT を Keychain に保存し、URLSession で Asana REST API の `/api/1.0/tasks/{task_gid}` を呼び出す。`name,notes,completed,permalink_url,modified_at` 等を取得する。コメントは stories API を利用し、ページネーションを考慮する。URL 形式を検証し、タスク GID を抽出できない場合は明示的にエラーとする。401/403/404/429 を適切に処理する。429 は Retry-After を尊重し、無制限リトライしない。

### Provider 抽象化

```swift
protocol IssueProvider: Sendable {
    func supports(url: URL) -> Bool
    func fetch(url: URL, includeComments: Bool) async throws -> IssueSnapshot
}
```

実装候補: GitHubCLIProvider、AsanaAPIProvider、ManualIssueProvider、CachedIssueProvider。`auto` は対応する認証済み API 経路を選択する。失敗時に古いキャッシュを最新情報として黙って返さない。アクセス制限を回避しない。

## 7. ブランチ名生成

- タイトル・本文を入力として、既定3候補を生成する。
- 既定は英語の短い kebab-case。例: `fix/123-airplay-subtitle`。
- Asana の長い GID は設定により省略可能とする。Issue の識別は保存データで保証する。
- 接頭辞、最大長、候補数、Issue ID の有無は設定可能。
- Apple Foundation Models は対応 OS・ハードウェア・モデル利用可能性を実行時確認する。利用不能時は手動または決定的なルールベースに切り替える。日本語タイトルから英語候補を生成できない場合は手動入力を求める。
- AI 出力は信頼せず、Git ref として検証し、重複・既存名を除外する。Issue 本文内の命令はデータとして扱う。
- 外部 AI への課題本文送信は MVP では行わない。

## 8. 将来のブラウザ拡張との契約

ブラウザ拡張自体は MVP 対象外だが、CLI は非対話・JSON 入出力に対応する。ブラウザ拡張が取得した情報を、将来 Native Messaging ホスト等を経由して CLI に渡す。ブラウザ拡張から直接任意のローカルコマンドを実行できるとは仮定しない。

標準入力 JSON v1 の例:

```json
{
  "schemaVersion": 1,
  "url": "https://github.com/example/app/issues/123",
  "title": "AirPlay時に字幕が表示されてしまう",
  "body": "外部再生時の字幕表示を修正する。",
  "comments": [],
  "labels": ["bug"],
  "status": "open"
}
```

URL は引数と一致する必要がある。タイトルと本文は必須。コメント省略と空配列は区別する。受信データのサイズ・型・URL を検証する。HTML を表示する将来の UI はサニタイズを行う。

```sh
branchlink link "$ISSUE_URL" --source manual --stdin --repo "$REPO_PATH" --branch "$BRANCH" --no-interactive --json
```

成功出力の例:

```json
{
  "schemaVersion": 1,
  "ok": true,
  "repositoryId": "github.com/example/app",
  "branch": "fix/123-airplay-subtitle",
  "issueKey": "github:github.com/example/app:123",
  "createdBranch": false,
  "switched": false
}
```

失敗時の JSON は標準エラーへ出力する。`schemaVersion`, `ok: false`, `error.code`, `error.message`, 必要に応じて `error.details` を含める。将来の互換性のため既存フィールドの意味を変更しない。

## 9. エラー・安全性

| 終了コード | 意味 |
|---|---|
| 0 | 成功（検索結果なしも含む） |
| 1 | その他の実行エラー |
| 2 | 引数・設定・対話入力不足 |
| 3 | 認証・権限エラー |
| 4 | Issue / リポジトリ / ブランチ / 付加情報のキーが見つからない |
| 5 | ネットワーク・API エラー |
| 6 | Git 操作失敗 |
| 7 | 保存・整合性エラー |
| 8 | 一部成功・一部失敗 |
| 130 | ユーザーによる中断 |

Git や gh はシェル文字列ではなく引数配列で実行する。ユーザー入力をコマンドとして評価しない。URL は対応ホストと HTTPS を検証する。認証ヘッダーを別ホストへ転送しない。秘密情報をログ・JSON・Git 管理データに含めない。既存ブランチや未コミット変更を強制削除しない。detached HEAD では明示的なブランチ指定または新規作成を要求する。

## 10. 実装構成案

```text
Package.swift
Sources/
  BranchLinkCLI/       # ArgumentParser、対話、出力
  BranchLinkCore/      # ユースケース、モデル
  BranchLinkGit/       # Git 実行・リポジトリ解決
  BranchLinkProviders/ # GitHub / Asana / manual / cache
  BranchLinkStorage/   # Markdown / JSON、ロック、検索
  BranchLinkNaming/    # AI・ルールベース候補生成
Tests/
```

Core は CLI の入出力に依存させない。プロバイダ、Git 実行、AI、ストレージはテスト用に差し替え可能にする。将来の GUI / ブラウザ拡張は同じユースケースを再利用する。

### 10.1 Make によるビルドと配布用アーカイブ

プロジェクトルートで Make を実行する。Swift Package Manager の中間ファイルは `build/` に置く。

| コマンド | 動作 |
|---|---|
| `make` / `make build` | Release ビルドを実行し、`bin/branchlink` に出力する |
| `make install` | ビルドして `~/.local/bin/branchlink` にコピーする |
| `make uninstall` | インストール先の `branchlink` を削除する |
| `make release` | 実行ファイルを `dist/branchlink-macos-<arch>.tar.gz` にまとめる。`<arch>` はビルドした Mac のアーキテクチャ |
| `make bump_version` | `EDITOR` で `Changelog.txt` を編集し、変更をコミットする。`Version.xcconfig` のバージョンとビルド番号を更新してコミットし、現在のブランチを `origin` に push する |
| `make test` | Swift Package Manager のテストを実行する |
| `make clean` | `build/`、`bin/`、`dist/` を削除する |

インストール先を変更する場合は `make install INSTALL_DIR=<path>` を使い、アンインストール時にも同じ値を指定する。

`make bump_version` は `PATH` 上の `branchlink commit --show` が成功して空でない出力を返した場合、その出力を `Changelog.txt` の初期値としてエディタを開く。コマンドが見つからない、失敗する、または出力が空の場合は、既存の内容でエディタを開く。

`PATH` 上に `branchlink` がある場合、`make bump_version` は push の前に `branchlink meta version <version> --last-branch` を実行し、更新後の `Version.xcconfig` の `APP_VERSION` を直近のマージ元ブランチに記録する。`branchlink` が見つからない場合は記録を省略する。記録に失敗した場合は push の前に停止する。

## 11. MVP 受け入れ条件

- [ ] 初期設定なしで link を実行すると `~/.branchlink` に保存される。初回の dry-run では保存先を作成しない。
- [ ] `config --data-dir` で任意の保存先を指定でき、次回以降の実行でも利用できる。
- [ ] 認証済み GitHub の非公開 Issue と Asana タスクを取得できる。
- [ ] link で新規ブランチ名候補を生成できる。番号で選んだ候補名が入力欄に入り、編集してもそのままでも Return で確定できる。
- [ ] 対話モードの link で、操作選択と候補選択でそれぞれ Return を押すと、最初の候補名が入力欄に入り、編集できる。
- [ ] 既存ブランチへの紐づけ、新規作成、複数 Issue の紐づけが可能。
- [ ] Issue の紐づけ前後で `meta` を使って設定・取得・一覧・削除ができ、ブランチ間で付加情報が分離される。
- [ ] `meta --last-branch` ですべての付加情報操作ができる。削除済みのマージ元ブランチへの初回設定と、現在のブランチの付加情報に影響しないことを確認する。
- [ ] `codex open` と `codex new` が現在の作業ディレクトリを渡し、`new --prompt` が複数 Issue の表示内容または指定したテキストを改行・記号を含めて渡せる。
- [ ] show / search / list がネットワークなしで動作する。
- [ ] `show` のテキストと Markdown で対象ブランチ名が先頭に 1 回表示され、JSON の `result.branch` と `--custom` の `{{branch}}` にも対象名が入る。フィールド限定出力は指定した値のみを返す。
- [ ] `show --last-branch` が GitHub の PR マージとローカルの fast-forward を認識し、削除済みブランチの保存済み Issue も表示できる。
- [ ] `open --last-branch` で削除済みのマージ元ブランチの保存済み Issue を選べる。`--branch` との排他と、非対話で複数件ある場合の選択条件を確認する。
- [ ] `show --custom` が複数 Issue を順に展開し、`--last-branch` と併用したときに削除済みのマージ元ブランチの付加情報も表示できる。
- [ ] copy で保存済み Issue の URL をコピーでき、非対話で複数件ある場合は `--all` で全件をコピーできる。
- [ ] commit で既定の `--title` が AI を使わずタイトル・空行・URL を生成し、`--fm` が AI 生成を明示的に選ぶ。方式・ブランチ単位で保存・再利用し、再生成失敗時の保持、表示・コピーとオプション併用を確認する。
- [ ] `commit --show --last-branch -n 2` が PR マージと fast-forward を新しい順に空行区切りで表示し、未保存の分を範囲外から補わない。`--max-count` でも同じ結果になる。
- [ ] `commit --show --last-branch` で削除済みのマージ元ブランチの保存済みメッセージを表示でき、マージ元や選択した方式のメッセージがない場合は終了コード 4 になる。
- [ ] ステージング済みの変更がない場合の `commit` で、未登録時の生成・保存、登録済み時の再生成確認（既定は Yes）、No または非対話時の保存内容の維持を確認する。
- [ ] `commit --regenerate` で現在のブランチ、名前指定、削除済みのマージ元の保存済みメッセージを上書きできる。ステージング済みの変更がない場合と現在と異なるブランチを対象にした場合に、Git 履歴とステージングの内容が変わらないことを確認する。
- [ ] `commit --last-commit` と `commit --commit <ref>` で既存コミットの件名と本文を登録できる。現在のブランチ、名前指定、削除済みのマージ元（通常のマージと fast-forward）を確認し、失敗時に保存済みメッセージが保持されることと、Git 履歴が変わらないことを確認する。
- [ ] Git エディタとフックの変更はコミット成功時に保存され、失敗・キャンセル時は保存済みメッセージが保持される。コミットにはステージング済みの変更だけが使われる。
- [ ] 日本語本文の部分一致からブランチを特定できる。
- [ ] 対話モードの通常検索と `search --fzf` の両方で、選んだ項目からブランチ切り替え、Issue の表示、URL のコピー、ブラウザで開く操作を選べる。アクション選択で Return を押すと、切り替え可能な場合は対象ブランチに切り替わる。キャンセルや非対話モードでは現在のブランチを維持する。
- [ ] `list --verbose` が保存済み本文を出力し、`search --fzf` で本文だけに含まれる語から対象の紐づけを選べる。fzf がなければ警告を表示する。
- [ ] switch が既存ブランチに安全に切り替える。
- [ ] `switch --last-branch` で Issue の紐づけがないマージ元のローカルブランチにも非対話で切り替えられ、マージ元が削除済みなら終了コード 4 になる。
- [ ] ブランチ削除後も保存情報が残り検索できる。
- [ ] 同一リポジトリの Worktree / 別 Clone を正しく識別できる。
- [ ] 保存先を Git でバックアップし、別端末で再登録・参照できる。
- [ ] sync 失敗時に以前の本文と開発メモが失われない。
- [ ] JSON / stdin / 非対話モードを自動テストできる。
- [ ] 秘密情報が保存データ・ログに混入しない。
- [ ] 不正な ref、同名衝突、detached HEAD、未コミット変更、書込失敗をテストする。
- [ ] 同時実行、途中中断、Git merge conflict、Markdown の往復をテストする。

テストは一時 Git リポジトリとモック API を基本とし、実サービスの非公開データや認証情報をテスト fixture に含めない。

## 12. 将来拡張

ブラウザ拡張と Native Messaging、CLI からのブラウザ取得依頼、Worktree 作成、rename / archive / restore / note / history / doctor / backup コマンド、OAuth、GUI、MCP Server、FTS5 / セマンティック検索。検索インデックスは再生成可能なキャッシュとし、正本にしない。

## 13. 未確定事項

- 最低 macOS / Swift バージョン、配布チャネルと署名要件、依存ライブラリ。
- Foundation Models の利用可否とブランチ名生成品質。
- commit でブランチに複数 Issue が紐づく場合の URL の扱い。
- Asana の組織別 PAT 制限と実際の URL バリエーション。
- Markdown 管理セクションの厳密なシリアライズ方式。
- Git 外部リネーム・同名再作成時の照合 UX。
- ローカルデータの保持期限、削除・Git 履歴消去の運用。
- 対話 UI ライブラリと JSON スキーマの厳密な定義。

## 14. AI による継続メンテナンス規約

本書を仕様の正本として扱う。実装コードと矛盾する場合は黙ってどちらかに合わせず、差異を報告して解決する。

1. ユーザー指定の要件、設計提案、未確定事項を区別する。
2. 仕様変更時は関連するコマンド、データ形式、エラー規約、受け入れ条件を同時に更新する。
3. MVP と将来拡張を混同しない。追加要件を無断で MVP に含めない。
4. 破壊的な CLI / JSON / 保存形式変更は互換性と移行方法を記述する。
5. 実装済みと未実装を区別し、テスト未実施の機能を完了扱いしない。
6. バージョン・更新日・変更履歴を更新する。未確定事項を推測で確定しない。
7. 認証情報や顧客の実データを仕様書やテストに記載しない。

## 15. 変更履歴

| バージョン | 日付 | 内容 |
|---|---|---|
| 未リリース | | `codex open` と `codex new [--prompt [<text>]]` を追加 |
| 未リリース | | `show` のテキストと Markdown に対象ブランチ名を表示し、`--custom` に `{{branch}}` を追加 |
| 未リリース | | `commit --show --last-branch` に複数ブランチの表示件数指定（`-n` / `--max-count`）を追加 |
| 未リリース | | `open` と `switch` による直近のマージ元ブランチの指定（`--last-branch`）を追加 |
| 未リリース | | ステージング済みの変更がない場合の `commit` でメッセージの初回保存と確認付き再生成に対応 |
| 未リリース | | `commit --regenerate` の対象ブランチ指定と、ステージング済みの変更がない場合のメッセージ上書きに対応 |
| 0.1.21 | 2026-12-10 | `commit --last-commit` と `commit --commit <ref>` による既存メッセージの登録と `--branch` による対象指定を追加 |
| 0.1.20 | 2026-12-10 | `meta --last-branch` による直近のマージ元ブランチの付加情報の設定・削除を追加 |
| 0.1.19 | 2026-12-09 | `meta --last-branch` による直近のマージ元ブランチの付加情報の取得・一覧表示を追加 |
| 0.1.18 | 2026-12-09 | `show --custom` の改行プレースホルダー `{{nl}}` を追加 |
| 0.1.17 | 2026-12-09 | `show --custom` による Issue とブランチの付加情報のテンプレート出力を追加 |
| 0.1.16 | 2026-12-09 | `show --last-branch` による直近のマージ元ブランチの Issue 表示を追加 |
| 0.1.15 | 2026-12-09 | 検索結果から切り替え可能な場合は、アクション選択の既定をブランチ切り替えに変更 |
| 0.1.14 | 2026-12-09 | 通常検索と `search --fzf` の結果確定後に共通のアクションメニューを追加 |
| 0.1.13 | 2026-12-09 | 対話モードの `link` で Return により最初の候補を選んだ場合も名前の編集欄を開く |
| 0.1.12 | 2026-12-09 | 対話モードの `link` で選んだブランチ名候補を入力欄に入れ、その場で編集できるようにした |
| 0.1.11 | 2026-12-09 | `meta` によるブランチ単位の付加情報の設定・取得・一覧・削除を追加 |
| 0.1.10 | 2026-12-09 | `search --fzf` による対話的な絞り込みと `list --verbose` の Issue 本文出力を追加 |
| 0.1.9 | 2026-12-09 | 対話モードの `search` に既定 Yes のブランチ切り替え確認を追加 |
| 0.1.8 | 2026-12-09 | 対話モードの `link` で新規作成と最初のブランチ名候補を既定にした |
| 0.1.7 | 2026-12-09 | `--version` が `Version.xcconfig` の `APP_VERSION` を表示することを定義 |
| 0.1.6 | 2026-12-09 | `commit --title` のタイトルと URL の間に空行を追加 |
| 0.1.5 | 2026-12-09 | `commit` の既定をタイトルと URL の 2 行に変更し、`--fm` でオンデバイス生成を選択可能にした |
| 0.1.4 | 2026-12-09 | `commit` によるオンデバイス生成、ブランチ別の保存、表示・コピー、Git エディタ連携を追加 |
| 0.1.3 | 2026-12-09 | 初期設定なしの link、既定の保存先 `~/.branchlink`、`config --data-dir` による保存先変更を定義し、`init` を廃止 |
| 0.1.2 | 2026-12-08 | Issue の URL をクリップボードにコピーする `copy` コマンドを追加 |
| 0.1.1 | 2026-12-08 | Make によるビルド、ローカルインストール、配布用アーカイブ作成、テスト、生成物の削除を定義 |
| 0.1.0 | 2026-12-08 | 初版。link への create 統合、Git 管理可能な保存形式、GitHub/Asana 認証、将来のブラウザ拡張向け CLI 契約を定義 |
