# OpenUsage, uonknomews edition

A fork of [robinebers/openusage](https://github.com/robinebers/openusage), the macOS menu bar meter for AI coding limits. This edition also watches your running Claude Code and Codex sessions, tells you when one needs you, and shows what your subscription is really worth.

## Live sessions

| | |
|---|---|
| **Session list** | Every Claude Code and Codex task, in a Claude and a Codex section with their own colours. Each row shows what it is doing now: thinking, writing, running a command, editing files, subagents, background work. |
| **Needs you ≠ done** | A session that ended by asking you something shows amber, not green. |
| **Usage-limit stops** | Cut-off sessions show when the limit resets. **Wake all** sends them `continue` once it has (needs Accessibility permission). |
| **Auto-clear** | A finished task disappears once you open it in the Claude app, by any route. |
| **Type to find** | Rest the cursor on the task panel and type: it searches every session by title and by what you typed in it. ↑↓ to pick, Return to open, Esc to clear. |
| **Sort** | Pick the order from the section header: recent activity, started, name, progress, or needs-you first. Remembered, and the floating panel follows it. |
| **Peek** | Rest the cursor on a task to see its last prompt, latest reply and current step beside the list. |
| **At a glance** | A running-task counter by the menu bar icon, and limit bars that stream light while a task is working. |

One-shot `codex exec` runs started by other tools are left out of the list.

## Sounds

One sound when a task finishes, another when it needs you.

- Your own `OpenUsage Done` and `OpenUsage Needs You` files go in `~/Library/Sounds`.
- Fill `~/Library/Sounds/OpenUsage Done Pool` and every finish plays a random one, never the same twice in a row.
- About one finish in twelve plays an easter egg from `~/Library/Sounds/OpenUsage Eggs` instead.

No sounds ship with the app. If you have Cruelty Squad, Minecraft (Java) or Geometry Dash installed, this fills both folders from your own copies (needs ffmpeg):

```sh
python3 script/fetch_game_sounds.py
```

## What your subscription saved you

- A card compares the last 30 days at API prices with what your plan costs, in the currency you pick.
- Share it as an image: amount, multiple, per-provider split, a joke and a meme.
- Live memes are optional (off by default, edgy). Right-click one to copy, share or save it.

## Look

Liquid Glass panels and compact, readable session rows on the dashboard. All motion uses one fast-in, slow-out curve with no bounce; rows snap to their new place when tasks reorder instead of sliding through each other.

## Build

macOS 15 or later.

```sh
script/build_and_run.sh
```

## Everything else

Providers, limits, privacy and the rest are unchanged from upstream: see the [original README](https://github.com/robinebers/openusage#readme) and [docs/](docs/README.md). MIT licensed, see [LICENSE](LICENSE); original app by Robin Ebers and contributors.
