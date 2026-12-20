# BranchLink

BranchLink は、Git ブランチに GitHub Issue や Asana タスクを紐づけ、ローカルに保存する macOS 用 CLI です。

```sh
make build
./bin/branchlink --help
```

`make install` で `~/.local/bin/branchlink` にインストールできます。コマンドの詳細は [Spec.md](Spec.md) を参照してください。

## 現在のディレクトリで Codex を開く

```sh
branchlink codex open                        # スレッド一覧を開く
branchlink codex new                         # 新しいスレッドを開く
branchlink codex new --prompt                # branchlink show の内容を渡す
branchlink codex new --prompt "差分を確認して" # 指定したテキストを渡す
```

値なしの `--prompt` は、現在のブランチに紐づくすべての Issue の本文や開発メモも Codex に渡します。指定したテキストを渡す場合は Issue の紐づけは不要です。

## コミットメッセージを生成する

現在のブランチに Issue を紐づけます。Git コミットを作る場合は、含める変更をステージングします。`branchlink commit` の既定は `--title` です。1 行目に Issue のタイトル、2 行目に空行、3 行目に URL を置いたメッセージを AI なしで作成し、Git エディタで開きます。`--fm` を指定すると、Issue のタイトル・本文とステージング済み差分を使って Apple Foundation Models で生成できます。`--fm` で新規生成するには Apple Intelligence が有効な環境が必要です。

```sh
branchlink link https://github.com/owner/repository/issues/123
git add -- path/to/changed-file
branchlink commit                            # Issue タイトルと URL でコミット
branchlink commit --title                    # タイトル方式を明示
branchlink commit --fm                       # オンデバイス AI で生成してコミット
branchlink commit --show                     # タイトル方式の保存済みメッセージを表示
branchlink commit --show --last-branch       # 直近のマージ元ブランチの保存済みメッセージを表示
branchlink commit --show --last-branch -n 2  # 直近 2 ブランチの保存済みメッセージを新しい順に表示
branchlink commit --last-branch --regenerate # 直近のマージ元ブランチの保存済みメッセージを再生成
branchlink commit --fm --copy                # AI 方式の保存済みメッセージをコピー
branchlink commit --fm --regenerate --show --copy # AI で再生成して表示・コピー
```

ステージング済みの変更がないときは、`branchlink commit` でメッセージだけを生成・保存できます。登録済みなら再生成するか確認します。Enter で再生成し、`n` で既存のメッセージを残します。`--regenerate` で確認を省略できます。この場合、`--fm` は最新コミットの差分を使います。

`--fm` の生成メッセージは最大 6 行です。1 行要約、空行、Issue URL、最大 3 行の変更概要が続きます。メッセージはデータディレクトリ（既定は `~/.branchlink`）にリポジトリ・ブランチ・方式ごとに保存され、次回に再利用されます。コミットが成功すると、Git が記録したメッセージで更新されます。`--regenerate` で選択した方式の初期メッセージを作り直せます。従来の保存済みメッセージは `--fm` で利用できます。

`--show --last-branch` に `-n 2`（または `--max-count 2`）を付けると、直近の異なる 2 ブランチを対象に、保存済みメッセージを空行で区切って表示します。未保存のブランチも件数に含みます。

`--show` と `--copy` はそれぞれ単独でも併用でも、エディタを開かずに実行できます。保存済みのメッセージを表示・コピーするだけなら、ステージング済みの変更や Apple Intelligence は不要です。新規生成・再生成には対象ブランチへの Issue 1 件の紐づけが必要です。`--regenerate` は、ステージング済みの変更がない場合や、`--last-branch` または `--branch <name>` で別のブランチを対象にした場合に、Git コミットを作らず保存済みメッセージを上書きします。

## 既存のコミットメッセージを登録する

Git に記録済みの件名と本文を、対象ブランチの保存済みメッセージとして登録できます。`--last-branch --last-commit` はマージ時点のマージ元コミットを使い、マージ元ブランチを削除した後も使えます。

```sh
branchlink commit --last-commit
branchlink commit --last-branch --last-commit
branchlink commit --branch feature/example --commit a1b2c3d
branchlink commit --show --branch feature/example
```
