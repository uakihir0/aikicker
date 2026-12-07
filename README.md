# aikicker

クラウドで動く AI Coding Agent を見張って、止まっていたら動かし直し、本当に人間の判断が必要なときだけエスカレーションするツールです。現時点の対応エージェントは **Devin** です（v3 Organization API）。

- 監視するセッションとリポジトリ（必要ならゴール）を YAML に宣言的に書く。ゴールを書かなければ、セッションのやり取りから「Devin が完了と言っていて、続きの作業が残っていないか」を判定する
- 定期実行（ローカルの `watch` コマンド、または GitHub Actions の cron）ごとに、ゴールの達成状況と Devin セッションの状態を確認する
- 未達のまま止まっていれば Devin にメッセージを送って再開させる（kick）
- Devin が質問して待っている場合は、LLM（[OpenCode Go](https://opencode.ai/docs/go/)）が「人間が答える必要があるか」を判定する。不要なら LLM が返答して進めさせ、必要なら Discord にエスカレーションする
- Discord のスレッドに人間が書いた返信は、次の実行で Devin に転送される

## 仕組み

```
watch (ローカル) / cron ──▶ 1 回分の監視 (tick)
                            │
                            ├─ 1. セッション特定 (sessionId 固定 / タグで最新を検索 / discover の条件に合うものを全部)
                            ├─ 2. エスカレーション中なら Discord スレッドの返信を回収 → Devin へ転送
                            ├─ 3. ゴール判定 (pr / ci / file / command → 全部通ったら llm)
                            ├─ 4. 判断 (下表)
                            └─ 5. state を保存 (.aikicker/state.json)
```

ゴール未達のときの判断:

| Devin の状態 (`status` / `status_detail`) | aikicker の動作 |
| --- | --- |
| `running` / `working`（活動あり） | 待機 |
| `running` / `working`（`stallMinutes` 以上活動なし） | kick |
| `running` / `finished`（完了と言っているがゴール未達） | 未達のチェック内容を添えて kick |
| `running` / `waiting_for_user` | LLM が判定 → 人間不要なら LLM の返答で kick / 必要ならエスカレーション |
| `running` / `waiting_for_approval` | エスカレーション（safe mode の承認は人間が行う） |
| `suspended` / `inactivity` | kick（メッセージ送信でセッションは自動再開する） |
| `suspended` / `user_request` | 待機（人がわざと止めたものには触らない） |
| `suspended` / クレジット・クォータ系 | エスカレーション |
| `exit` / `error`、またはセッションがない | エスカレーション（`onSessionEnded: create` なら新しいセッションを作る） |
| `new` / `claimed` / `resuming` | 待機 |

安全装置:

- 同じセッションへの kick は `kickCooldownMinutes` 以上あけ、`maxKicks` 回を超えたらエスカレーションに切り替える
- エスカレーション中は kick も再エスカレーションもしない。人間が返信するか、セッションの状態が変わる（Devin の画面で直接答えた等）と解除される
- ゴールを達成したターゲットは以後スキップする。ゴール定義を書き換えると再び監視対象になる
- aikicker が Devin に送るメッセージには必ず `[aikicker]` を先頭に付ける

## Discord での返信の流れ

短い間隔で起動する cron でも常駐の `watch` でも同じように動くよう、**Bot トークンで REST API をポーリング**する方式にしています（Gateway 接続や Interactions エンドポイントは不要）。

1. エスカレーションのたびに、設定したチャンネルに投稿し、その投稿からスレッドを作る
2. 次回以降の実行で、そのスレッドの新しいメッセージを読む
3. 許可されたユーザー（`allowedUserIds`）の返信を、まとめて Devin のセッションに転送する
4. 転送したらスレッドに「Forwarded to Devin」と書き、エスカレーションを閉じる。kick 回数もリセットする

スレッド内で使えるコマンド:

| コマンド | 動作 |
| --- | --- |
| （普通の文章） | Devin に転送 |
| `!pause` | このターゲットの kick とエスカレーションを止める |
| `!resume` | 再開する（エスカレーションを閉じ、kick 回数をリセット） |
| `!done` | ゴール達成扱いにして監視を終える |

返信が Devin に届くまでの遅延は実行間隔（既定 15 分）です。急ぎの場合は Devin の画面で直接答えても構いません。その場合はセッションの状態変化を検知してエスカレーションが自動で閉じます。

Discord を設定しない場合はログ（GitHub Actions のジョブログとジョブサマリー）に出力するだけになります。

### Discord Bot の準備

1. [Discord Developer Portal](https://discord.com/developers/applications) でアプリケーションを作り、Bot を追加してトークンを控える
2. **Bot → Privileged Gateway Intents → Message Content Intent を有効にする**（無効のままだと返信の本文が空で届く）
3. OAuth2 URL Generator で `bot` スコープと次の権限を付けてサーバーに招待する
   - View Channels / Send Messages / Create Public Threads / Send Messages in Threads / Read Message History
4. エスカレーション用チャンネルの ID と、Devin に指示してよい人のユーザー ID を控える（Discord の開発者モードで右クリック →「ID をコピー」）

> [!WARNING]
> `allowedUserIds` を空にすると、スレッドに書き込める人なら誰でも Devin に指示できてしまいます。必ず設定してください。

## 設定ファイル

実際に使う設定はリポジトリ直下の [aikicker.yaml](aikicker.yaml) です（CLI の既定の読み込み先）。全オプションを使った例は [examples/aikicker.yaml](examples/aikicker.yaml) にあります。

```yaml
version: 1
devin:
  orgId: org-xxxxxxxx         # または環境変数 DEVIN_ORG_ID
notify:
  discord:
    channelId: "123456789012345678"
    allowedUserIds: ["234567890123456789"]
targets:
  - name: dark-mode
    repo: acme/web-app
    goal:
      description: |
        設定画面にダークモードの切り替えを追加する。選んだテーマはリロード後も保持される。
      checks:
        - type: pr          # Devin が作った PR がマージ済み
          state: merged
        - type: ci          # その PR の CI が全部 green
        - type: llm         # 上のチェックが全部通ったら LLM が PR の差分を見て判定
          criterion: テーマの選択が永続化され、読み込み時に復元される
    devin:
      tags: ["aikicker:dark-mode"]   # このタグが付いた最新セッションを監視
```

### チェックの種類

| type | 内容 | 主なオプション |
| --- | --- | --- |
| `pr` | PR の状態 | `state: merged \| open`、`repo`、`number` |
| `ci` | PR の head コミットの Check Runs とコミットステータス | `required: [名前...]`（省略時は報告された全チェック）、`repo`、`number` |
| `file` | リポジトリ内のファイル | `repo`、`path`、`ref`、`contains`、`matches`（正規表現）、`exists: false` |
| `command` | シェルコマンドの終了コード 0 | `run`、`cwd`、`timeoutSeconds` |
| `llm` | 自然言語の受け入れ条件を、PR の差分などを証拠に LLM が判定 | `criterion`（省略時は `goal.description`） |
| `session` | セッションのやり取りを LLM が読み、完了していて残作業がないかを判定（**既定**） | `criterion`（追加の条件）、`recentMessages`（既定 30） |

- `llm` / `session` 以外のチェックを先に評価し、全部通ったときだけ LLM のチェックを評価します（トークン節約）
- `goal`（または `checks`）を省略すると、`session` チェックだけで判定します

### session チェック（セッションの文章で判定）

長く続くセッション（「仕様どおりに完成させる」など）は、PR の状態では完了を判定しにくいので、Devin とのやり取りの文章で判定します。

- LLM に渡すのは、最初の指示（タスクの定義）と直近 `recentMessages` 件のメッセージです。`goal.description` や `criterion` を書いた場合はそれも渡します
- 「完了した」と言っていて、残作業・次のステップ・未解決の問題・未マージの PR・回答待ちの質問がなければ達成です。続きがあれば未達で、LLM がまとめた残作業を kick のメッセージに入れて Devin に送ります
- Devin が作業中（`working`）の間は判定しません（止まってから判定します）
- 同じやり取りに対する判定結果は state に保存して使い回すので、新しいメッセージが来るまで LLM は呼ばれません

```yaml
targets:
  - name: sai
    repo: uakihir0/sai
    devin: { sessionId: 202770c8da924776a27280955a21dd05 }   # goal を書かなければ session チェックで判定
```
- `llm` チェックには PR のタイトル・本文・変更ファイル・差分・Devin の直近メッセージが証拠として渡されます

### 複数リポジトリにまたがるセッション

Devin のセッションは複数のリポジトリで PR を作ることがあるので、ターゲットには `repos` で複数のリポジトリを書けます（`repo: x` は `repos: [x]` の省略形）。

```yaml
  - name: checkout-v2
    repos: [acme/api, acme/web]
    goal:
      description: API と Web の両方に新しい決済フローを入れる
      checks:
        - type: pr              # repo 省略: PR があるリポジトリそれぞれで、最新の PR がマージ済み
          state: merged
        - type: pr              # repo 指定: acme/api に PR があり、マージ済み
          repo: acme/api
        - type: ci
          repo: acme/web
          required: ["e2e"]
        - type: file
          repo: acme/api        # 複数リポジトリのターゲットでは file に repo が必須
          path: openapi.yaml
          contains: /v2/checkout
```

- `pr` / `ci` で `repo` を省略すると、Devin がそのセッションで報告した PR のうち、ターゲットの各リポジトリで番号が最大のものをすべて評価します（PR がまだ 1 つもなければ未達）。PR が必須のリポジトリは `repo` を指定したチェックを足してください
- `ci` の `required` はリポジトリごとにチェック名が違うことが多いので、`repo` と一緒に使うのがおすすめです
- `file` と `number` 指定は、複数リポジトリのターゲットでは `repo` が必須です（設定の検証でエラーになります）
- ターゲットの `repos` に含まれないリポジトリの PR は評価しません（`llm` チェックには「対象外の PR がある」と伝えます）
- `onSessionEnded: create` で作るセッションには `repos` 全部を渡します

1 つのセッションを複数のターゲットで監視することもできます（例: リポジトリごとにゴールを分ける）。その場合、kick のクールダウンはセッション単位で共有し、どれか 1 つのターゲットがエスカレーション中なら他のターゲットは待機するので、同じセッションに kick やエスカレーションが重なることはありません。

### セッションの特定

Devin の API ではセッションの「ピン留め」を取得できないので、監視したいセッションは `aikicker.yaml` に `sessionId` で列挙します。

- `devin.sessionId` を書くとそのセッションに固定されます
- 書かない場合は `devin.tags`（既定は `aikicker:<name>`）が全部付いた、アーカイブされていない最新のセッションを使います。Devin 側でセッションにタグを付けておいてください
- `policy.onSessionEnded: create` にすると、セッションがない・終了した場合に新しいセッションを作ります（同じタグ付き、`maxSessions` 回まで）。プロンプトは `devin.prompt`、省略時はゴールとチェックから自動生成します

### 条件に合うセッションを自動で監視する（discover）

`targets` にセッションを 1 つずつ書く代わりに、`discover` に条件を書くと、毎回の実行でアーカイブされていないセッションを一覧して、条件に合うものをすべて監視します。新しく作ったセッションも、条件に合えば次の実行から自動で対象になります。

```yaml
defaults:
  policy:
    keepAlive: true        # discover のターゲットにも defaults.policy が効く
discover:
  - titlePrefix: "[yolo]"                       # タイトルがこの文字列で始まる（大文字小文字を区別）
    repos: [uakihir0/svai, uakihir0/ovelo]      # このどれかのリポジトリで作業している
    # policy: { stallMinutes: 30 }              # このルールだけのポリシー（任意）
```

- 書いた条件をすべて満たすセッションが対象です（`titlePrefix` と `repos` のどちらか一方だけでも可）。`repos` は「どれか 1 つを含む」です
- Devin の API はセッションのリポジトリを返さないので、**セッションが作った PR の URL からリポジトリを判定**します。PR をまだ 1 つも作っていないセッションは、最初の PR ができるまで `repos` の条件に合いません
- ターゲット名はタイトルから prefix を除いたものです（`[yolo]ovelo1` → `ovelo1`）。名前が重なったらセッション ID の先頭を付けます。state にすでにそのセッションの記録があれば、その名前を使い続けます（タイトルを変えても kick 回数などは引き継がれます）
- ターゲットの `repos` は、そのセッションが PR を作ったリポジトリ全部です。ゴールは `session` チェック（セッションのやり取りで判定）です
- `targets` で `sessionId` を固定したセッションは、`targets` 側の設定を優先します
- `onSessionEnded: create` は使えません（作ったセッションのタイトルが条件に合わないため）
- セッションの一覧は最大 1,000 件（100 件 × 10 ページ）まで見ます

### LLM（OpenCode Go）

`llm` チェックと `waiting_for_user` の判定には OpenCode Go を使います。OpenAI 互換の Chat Completions エンドポイント（`https://opencode.ai/inference/go/openai/v1`）を呼びます。

```yaml
llm:
  provider: opencode-go
  model: deepseek-v4.1-flash  # 既定値。使えるモデルは https://opencode.ai/inference/go/v1/models
  # effort: high              # reasoning_effort として送る（deepseek-v4.1-flash は low / high / max）
  # jsonSchema: false   # structured output に対応していないモデルを使う場合
```

- 返答は JSON Schema で形を指定し（`response_format: json_schema`）、受け取った後もスキーマで検証します。形が合わなければ 1 回だけ指摘して聞き直します
- OpenCode Go の要件に合わせて、User-Agent は `aikicker/0.1.0`、`x-opencode-session` には「ターゲット・セッション・用途」ごとに固定の ID を送ります
- モデル一覧の `capabilities.structured_output` が `true` でないモデル（例: `minimax-m3`、`hy4`）を使う場合は `jsonSchema: false` にしてください。その場合もプロンプトでスキーマを指示し、返答を検証します
- 既定の `deepseek-v4.1-flash` を使うには、OpenCode Console の workspace のプライバシー設定でリージョンを **Global** にしておく必要があります
- `deepseek-v4.1-flash` は平日の UTC 01:00–04:00 と 06:00–10:00（日本時間 10:00–13:00 と 15:00–19:00）は利用枠の消費が 2 倍になります
- 使った分は OpenCode Go の利用枠（5 時間・週・月）から引かれます。`llm` チェックは他のチェックが全部通ったときだけ、`waiting_for_user` の判定は Devin が待っているときだけ呼ぶので、通常の監視ではほとんど消費しません

### ポリシー

`defaults.policy` に全体の既定値、各ターゲットの `policy` に上書きを書きます。

| キー | 既定値 | 意味 |
| --- | --- | --- |
| `maxKicks` | 5 | 1 セッションあたりの kick 上限。超えるとエスカレーション |
| `kickCooldownMinutes` | 30 | kick の最小間隔 |
| `stallMinutes` | 60 | `working` のまま活動がない時間がこれを超えたら停滞とみなす |
| `onSessionEnded` | `escalate` | セッション終了・不在時の動作（`escalate` / `create`） |
| `maxSessions` | 3 | aikicker が作るセッションの上限 |
| `keepAlive` | `false` | セッションを絶対に休ませない（下記） |

### keepAlive（セッションを止めない）

ゴールのない、終わりのないプロジェクト向けです。`keepAlive: true` にすると次のように動きます。

- 止まったセッションは必ず起こす。人が止めた（`user_request`）セッションも起こす
- 「完了」と判定しても監視を終えない。止まったら、元の指示と照らした見直し、取りこぼしの解消、性能・正しさ・テスト・ドキュメントの改善を続けるよう指示する
- 人間の判断が必要そうな質問でも止めない。最も妥当な仮定で進めるか、その項目を記録して後回しにして残りを続けるよう指示する（人間には通知だけ）
- `maxKicks` の上限で人間に回さない。ただし、Devin が前回の kick に反応していない間は `kickCooldownMinutes` だけ待つ
- メッセージでは直せないもの（セッション終了、クレジット切れ、safe mode の承認待ち）だけは、これまでどおりエスカレーションする
- **アーカイブしたセッションは起こさない**。セッションを引退させたいときは Devin でアーカイブしてください

## 必要な認証情報

| 環境変数 | 用途 |
| --- | --- |
| `DEVIN_API_KEY` | Devin の service user のキー（`cog_...`）。セッションの参照・メッセージ送信・作成に使う |
| `DEVIN_ORG_ID` | Devin の組織 ID（設定ファイルに書く場合は不要） |
| `GITHUB_TOKEN` | 対象リポジトリの PR / Checks / Contents の読み取り。未設定なら GitHub CLI のトークン（`gh auth token`）を使う |
| `OPENCODE_API_KEY` | OpenCode Go の API キー。`llm` チェックと `waiting_for_user` の判定に使う（LLM を呼ぶときだけ必要） |
| `DISCORD_BOT_TOKEN` | `notify.discord` を設定した場合 |

## 実行

認証情報は `.env` に書きます（`.env.example` をコピーして値を入れる。`.env` は git 管理外）。`pnpm start` は `.env` を自動で読み込みます。

```sh
pnpm install
cp .env.example .env   # 値を記入
pnpm start validate              # aikicker.yaml の検証のみ
pnpm start run --dry-run         # 判定だけ行い、Devin/Discord には何も送らない
pnpm start run                   # 1 回分の監視を実行
pnpm start run -t dark-mode      # 特定のターゲットだけ
```

Node.js 24 以上が必要です（TypeScript をビルドせずに Node の型除去機能で直接実行します）。いずれかのターゲットでエラーが起きると終了コード 1 を返します。

### ローカルで定期実行する（watch）

よく使う操作は `Makefile` にまとめてあります（`make help` で一覧）。

```sh
make start      # バックグラウンドで監視を開始（5 分ごと、ログは .aikicker/watch.log）
make status     # 動いているかと直近のログ
make logs       # ログを追いかける
make stop       # 止める（実行中の tick を終えてから）
make restart    # 再起動（コードや .env を変えたとき）
make run        # 今すぐ 1 回だけ実行
make dry-run    # 判定だけ（Devin には送らない）
make start INTERVAL=10m   # 間隔を変える
```

`make` を使わない場合は次のとおりです。

```sh
pnpm watch                  # 今すぐ 1 回実行し、以後 15 分ごとに実行（Ctrl-C で停止）
pnpm watch -i 30m           # 間隔を変える（90s / 15m / 1h / 1h30m など。最短 1m）
pnpm watch --dry-run        # 判定だけを定期的に行う
pnpm watch 2>&1 | tee -a .aikicker/watch.log   # ログをファイルにも残す
```

- 間隔は各 tick の開始時刻から数えます。tick が間隔より長くかかったときは、終わり次第すぐ次を実行します
- `aikicker.yaml` は tick のたびに読み直すので、ターゲットの追加やゴールの変更は再起動なしで反映されます。設定に誤りがあるとその tick はエラーをログに出してスキップし、次の tick でまた読み直します。`.env` は起動時にしか読まないので、認証情報を変えたら再起動してください
- Ctrl-C（SIGINT / SIGTERM）を受けると、実行中の tick を最後まで終えて state を保存してから止まります。もう一度押すと即座に終了します
- Mac がスリープしていた間に予定時刻を過ぎた場合は、復帰後すぐに次の tick を実行します
- ターミナルを閉じても動かし続けたいときは、バックグラウンドで起動してログをファイルに出す: `nohup node --env-file-if-exists=.env src/cli.ts watch -i 5m >> .aikicker/watch.log 2>&1 &`。止めるときは `pkill -f "cli.ts watch"`（SIGTERM なので実行中の tick を終えてから止まる）、ログは `tail -f .aikicker/watch.log`
- `watch` と `run` は state ファイルのロック（`.aikicker/state.json.lock`）を取るので、同じ state に対して 2 つ同時には動きません。`watch` 中に `run` を実行するとエラーで止まります。異常終了で残ったロックは、次の起動時に自動で引き継ぎます

### GitHub Actions で定期実行する（任意）

ローカルで動かさずに GitHub Actions で回すこともできます。ローカルの `watch` と同時に使うと state が別々になり、同じセッションに二重に kick してしまうので、どちらか一方にしてください。

このリポジトリ自体に設定（[aikicker.yaml](aikicker.yaml)）とワークフロー（[.github/workflows/aikicker.yml](.github/workflows/aikicker.yml)）を置いて運用します。

1. リポジトリの Settings → Secrets and variables → Actions に登録する
   - Secrets: `DEVIN_API_KEY`、`OPENCODE_API_KEY`、`DISCORD_BOT_TOKEN`（Discord を使う場合）、`AIKICKER_GITHUB_TOKEN`（他のリポジトリを監視する場合）
   - Variables: `DEVIN_ORG_ID`、`AIKICKER_ENABLED=true`
2. `aikicker.yaml` にターゲットを書いて push する

- `AIKICKER_ENABLED` が `true` でない間は、ジョブは実行されません（secrets を登録する前に cron が失敗し続けないため）
- 15 分ごとに 1 回実行し、`concurrency` で同時実行を防ぎます。手動実行（workflow_dispatch）では `dry_run` を選べます
- state（kick 回数、エスカレーション中のスレッド、Discord の既読位置）は `actions/cache` で次の実行に引き継ぎます
- 結果はジョブサマリーに表で出ます
- 既定の `GITHUB_TOKEN` はこのリポジトリしか読めません。監視対象のリポジトリの PR / Checks / Contents を読める fine-grained PAT か GitHub App のトークンを `AIKICKER_GITHUB_TOKEN` に設定してください
- このリポジトリを public にすると、設定（監視対象のリポジトリ名など）とジョブサマリー（判定理由）が公開されます

## 開発

```sh
pnpm typecheck
pnpm test
```

## 制限事項・今後

- 対応エージェントは今のところ Devin のみ（`src/devin/` と同じインターフェースで他のエージェントも追加できる構成にしています）
- `findLatestSession` はタグで絞り込んだ一覧（最大 5 ページ）から探します。古いセッションを監視する場合は `sessionId` で固定してください
- `discover` はリポジトリを PR の URL から判定するので、PR をまだ作っていないセッションは `repos` の条件では見つかりません
- `actions/cache` は 7 日間アクセスがないと消えます。cron が止まっていた期間が長いと state がリセットされます（kick 回数・エスカレーション状態・達成済みの記録が初期化されます。達成済みのターゲットは再判定され、もう一度達成通知が出ます）
