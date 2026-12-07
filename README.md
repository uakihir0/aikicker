# aikicker

A macOS app that watches cloud AI coding agents, wakes them up when they stall, and only bothers a human when a decision really needs one. The supported agent today is **Devin** (v3 Organization API).

- Pick the sessions to watch by session ID, by tag, or by rule (title prefix and repositories). Without an explicit goal, aikicker reads the session conversation and decides whether Devin says it is done with nothing left to do.
- At a fixed interval, it checks each session's state and its goal.
- If a session stopped before the goal is met, aikicker sends it a message to continue (a *kick*).
- If Devin stopped to ask something, an LLM ([OpenCode Go](https://opencode.ai/docs/go/)) decides whether a human has to answer. If not, the LLM answers and Devin continues; if so, aikicker escalates through Discord or a macOS notification.
- Replies written by a human in the Discord thread are forwarded to Devin on the next check.

The app's interface is in Japanese; screen and button names below are given with their Japanese labels.

## Install

Requires macOS 26 or later.

### Download

Download the latest `aikicker-<version>.zip` from [Releases](https://github.com/uakihir0/aikicker/releases), unzip it, and move `aikicker.app` to the Applications folder.

The build is not notarized by Apple, so macOS blocks it the first time. Either:

- try to open it once, then click **Open Anyway** in System Settings → Privacy & Security, or
- remove the quarantine attribute: `xattr -dr com.apple.quarantine /Applications/aikicker.app`

### Build from source

Requires Xcode 26 or later and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).

```sh
make install   # build and copy to /Applications/aikicker.app
make run       # build and launch
make open      # generate Aikicker.xcodeproj from project.yml and open it in Xcode
make test      # run the engine tests
make icon      # regenerate the app icon (Scripts/make-icon.swift)
```

Builds are ad-hoc signed by default (they run only on the machine that built them). To sign with your own Apple Development certificate — so the Keychain stops asking for access after every rebuild — create `Config/Signing.local.xcconfig` (ignored by git):

```
AIKICKER_TEAM = <your team ID>
AIKICKER_SIGN_IDENTITY = Apple Development
```

### Releasing

Pushing a tag that starts with `v` makes GitHub Actions ([release.yml](.github/workflows/release.yml)) test, build, and publish a release with the zip attached:

```sh
git tag v0.3.0
git push origin v0.3.0
```

Running the workflow manually builds without releasing; the zip is attached to the run as an artifact.

## Getting started

On first launch, choose **Import** (インポート) to restore an export from another Mac, or **Start fresh** (新しく作る) to begin with a `[yolo]` rule. Then enter your API keys under **Settings** (設定) and press **Start** (監視を開始) on the monitor screen.

| Screen | What it does |
| --- | --- |
| **Monitor** (モニター) | Start/stop watching, run a check now, time until the next check. One card per watched session: Devin's state, what aikicker last did, repositories, PR count, stall time. Open a card for the check results, history, and actions: check now, pause, mark done, close an escalation, reset, or send Devin a message. |
| **Watch list** (監視対象) | Rules (ルール) that watch every session matching a condition, with a live preview of the matches, and targets (ターゲット) that watch one session given by ID or tag, each with its own goal, checks and policy. Add from **Add** (追加); delete from the editor, the context menu, or ⌫. |
| **Settings** (設定) | API keys, Devin, LLM, Discord, default policy, check interval, launch at login. |
| **Transfer** (移行) | Export or import everything in one file. |
| **Activity** (アクティビティ) | The monitoring log. |

- Edits are used only after **Save** (⌘S). Settings with problems can be saved, but monitoring does not run until they are fixed.
- Closing the window keeps monitoring running from the menu bar icon.
- If the Mac slept through a scheduled check, the check runs right after it wakes up.

### Transfer (export and import)

From the **Transfer** screen, the toolbar, or the File menu (⇧⌘E / ⇧⌘I).

- **Export** writes everything on this Mac into one YAML file: settings, API keys and tokens, monitoring state (kick counts, escalations, cached LLM verdicts) and app preferences. **The API keys and tokens are included as plain text** — keep the file private.
- **Import** reads an exported file and replaces everything it contains, after showing what will change. Anything not in the file stays as it is.

### Where data is stored

| Data | Location |
| --- | --- |
| Settings | `~/Library/Application Support/aikicker/config.yaml` |
| API keys and tokens | Login Keychain (item `aikicker`) |
| Monitoring state | `~/Library/Application Support/aikicker/state.json` |
| App preferences | `~/Library/Application Support/aikicker/preferences.json` |
| Log | `~/Library/Application Support/aikicker/activity.log` |

## How it works

Each check (tick):

1. Find the sessions: pinned session IDs, the newest session with the target's tags, and every session matching a rule.
2. If an escalation is open, collect replies from its Discord thread and forward them to Devin.
3. Evaluate the goal: deterministic checks first (PR, CI, file, command); the LLM checks only if all of those pass.
4. Decide what to do (table below).
5. Save the state.

When the goal is not met:

| Devin state (`status` / `status_detail`) | aikicker |
| --- | --- |
| `running` / `working`, with recent activity | waits |
| `running` / `working`, no activity for the stall time | kicks |
| `running` / `finished` (says it is done, but the goal is not met) | kicks, listing the unmet checks |
| `running` / `waiting_for_user` | asks the LLM: kicks with the LLM's answer if no human is needed, otherwise escalates |
| `running` / `waiting_for_approval` | escalates (safe-mode approvals are for humans) |
| `suspended` / `inactivity` | kicks (a message resumes the session) |
| `suspended` / `user_request` | waits (someone stopped it on purpose) |
| `suspended` / credits or quota | escalates |
| `exit` / `error`, or no session | escalates, or starts a new session if the policy says so |
| `new` / `claimed` / `resuming` | waits |

Safeguards:

- Kicks to the same session are spaced by the kick interval, and after the kick limit aikicker escalates instead. Progress (a PR opened, merged or closed) resets the count.
- While an escalation is open, aikicker neither kicks nor escalates again. It closes when a human replies or the session's state changes (for example, someone answered in Devin directly).
- A target whose goal is met is skipped from then on; changing its goal makes it active again.
- Every message aikicker sends to Devin starts with `[aikicker]`.

### Checks

A goal passes only when all of its checks pass.

| Check | Passes when |
| --- | --- |
| **PR** | Devin's PR is merged (or open). Optionally for one repository or a specific PR number. |
| **CI** | All check runs and commit statuses on the PR's head commit are green, or only the required ones. |
| **File** | A file exists (or not) in a repository, optionally containing a string or matching a regular expression. |
| **Command** | A shell command exits with 0. It runs in your login shell, so it has the same `PATH` as your terminal. |
| **LLM** (LLM 判定) | The LLM judges a natural-language criterion met, using the PRs, their diffs and Devin's messages as evidence. |
| **Completion** (完了判定) | The LLM reads the conversation and finds that Devin says the work is finished, with no remaining tasks, unmerged PRs or open questions. **This is the default when a target has no checks.** |

- The LLM checks run only after every other check passes, to save tokens.
- The completion check is skipped while Devin is working. Its verdict is cached until new messages arrive, and when it fails, the remaining work it found is included in the kick.
- A session can open PRs in several repositories; a target can list several. PR and CI checks without a repository look at the newest PR in each repository.

### Rules

A rule watches every non-archived session that matches all of its conditions: a title prefix (case-sensitive) and/or repositories (any of them). Sessions are re-discovered on every check, so new sessions are picked up automatically.

- Devin's API does not return a session's repositories, so they are taken **from the PRs the session opened**. A session without a PR yet does not match a repository condition.
- Each match is shown under the title without the prefix (`[yolo]ovelo1` → `ovelo1`), and keeps its name and history even if the title changes later.
- A session pinned by a target is handled by that target, not by a rule.

### Policy

The default policy is set under **Settings**; each rule and target can override any field.

| Setting | Default | Meaning |
| --- | --- | --- |
| Keep alive (止めない) | off | Never let the session rest (see below). |
| Stall time (停滞とみなす時間) | 60 min | A `working` session with no activity for this long is kicked. |
| Kick interval (起こす間隔) | 30 min | Minimum time between kicks while Devin has not answered the last one. |
| Kick limit (起こす上限) | 5 | Kicks without progress before escalating. |
| When the session ends (セッション終了時) | notify a human | Or start a new session (targets only), up to a limit. |

### Keep alive

For open-ended projects with no finish line. With keep alive on:

- Stopped sessions are always woken, including ones a person put to sleep.
- "Done" never ends watching; when the session stops, Devin is told to re-verify the project and keep improving performance, correctness, tests and docs.
- Questions that seem to need a human do not stop the session: Devin is told to proceed on its best assumption or defer the item and continue (the human is only notified).
- The kick limit does not apply; the kick interval still does.
- Things a message cannot fix (session ended, out of credits, safe-mode approval) are still escalated.
- **Archived sessions are never woken.** Archive a session in Devin to retire it.

## LLM (OpenCode Go)

The LLM checks and the waiting-for-user triage use OpenCode Go's OpenAI-compatible Chat Completions endpoint. The default model is `deepseek-v4.1-flash`; see the [model list](https://opencode.ai/inference/go/v1/models).

- Replies are requested as JSON Schema structured output and validated; an invalid reply is retried once. Turn off structured output in Settings for models without `structured_output` support.
- `deepseek-v4.1-flash` requires the workspace region to be **Global** in the OpenCode Console privacy settings.
- Usage counts against your OpenCode Go quota. The LLM is called only when a session has stopped or is waiting, and verdicts are cached, so normal monitoring uses very little.

## Discord

Optional. Escalations are posted to a channel with a thread per escalation, and the bot polls the thread over the REST API (no gateway connection needed).

1. Each escalation is posted to the channel, and a thread is opened on it.
2. On later checks, new messages in the thread are read.
3. Replies from allowed users are forwarded to the Devin session together.
4. After forwarding, the thread says "Forwarded to Devin", the escalation closes and the kick count resets.

| In the thread | Effect |
| --- | --- |
| (any text) | forwarded to Devin |
| `!pause` | stop kicking and escalating this target |
| `!resume` | resume (closes the escalation, resets the kick count) |
| `!done` | treat the goal as met and stop watching |

Replies reach Devin at the next check. Answering in Devin directly also works; the escalation closes when the session's state changes. Without Discord, escalations appear as macOS notifications and in the Activity log, and the target's detail view has the same actions.

Setting up the bot:

1. Create an application in the [Discord Developer Portal](https://discord.com/developers/applications), add a bot, and copy its token.
2. Enable **Bot → Privileged Gateway Intents → Message Content Intent** (otherwise replies arrive empty).
3. Invite it with the `bot` scope and View Channels, Send Messages, Create Public Threads, Send Messages in Threads, and Read Message History.
4. Copy the channel ID and the user IDs allowed to instruct Devin (Developer Mode → right-click → Copy ID).

> [!WARNING]
> With no allowed user IDs, anyone who can post in the thread can instruct Devin.

## API keys

Entered under **Settings → API keys** and stored in the Keychain.

| Key | Used for |
| --- | --- |
| Devin API key | Required. A service user key (`cog_...`) to read sessions, send messages and create sessions. |
| Devin Organization ID | Your Devin organization (`org-...`). |
| GitHub token | Reading PRs, checks and files of the watched repositories. If empty, the GitHub CLI's token (`gh auth token`) is used. |
| OpenCode Go API key | The LLM checks and triage. |
| Discord bot token | Required when Discord notifications are on. |

## Development

```
App/                      SwiftUI app (screens, scheduling, Keychain, transfer)
Packages/AikickerCore/    Monitoring engine (settings, Devin / GitHub / OpenCode Go / Discord clients, checks, decisions, state)
project.yml               XcodeGen project definition
```

## Limitations

- Devin is the only supported agent so far; others can be added behind the same `DevinAPI`-style protocol.
- Finding a session by tag searches the newest 500 sessions with that tag; pin older sessions by ID.
- Rules match repositories from PR URLs, so a session without PRs is not found by a repository condition.
- Monitoring runs only while the app is running; turn on **Launch at login** (ログイン時に起動) to keep it going.
