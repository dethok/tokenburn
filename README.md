# 🔥 TokenBurn

![build](https://github.com/dethok/tokenburn/actions/workflows/build.yml/badge.svg)

A free, native macOS menu bar app for watching your Claude Code and Codex usage: live rate-limit gauges, a Liquid Glass popover, and a local, on-device API-equivalent cost audit of your own session logs.

## Install

```
brew tap dethok/tap
brew trust dethok/tap
brew install tokenburn
```

Homebrew refuses formulae from a tap you haven't trusted, hence the `brew trust` line.

This builds TokenBurn from source on your machine (there is no signed download yet), so it needs what Requirements lists. The app is put in `$(brew --prefix)/opt/tokenburn/TokenBurn.app`, and the `tokenburn` command starts it. It has no Dock icon; look in the menu bar. To have it in your Applications folder, link it there:

```
ln -s "$(brew --prefix)/opt/tokenburn/TokenBurn.app" /Applications/TokenBurn.app
```

### Manual build (fallback)

```
git clone https://github.com/dethok/tokenburn.git
cd tokenburn
bash build.sh
```

This builds the app and installs it to `~/Applications/TokenBurn.app`. Launch it from Finder or `open ~/Applications/TokenBurn.app`.

## Requirements

- Installing needs macOS 15.6 or later with Swift 6.2, because it builds from source.
  - macOS 26 or later: run `xcode-select --install`, or update older Command Line Tools in System Settings > General > Software Update.
  - macOS 15: Software Update stops at older tools (16.4). Get Xcode 26.3 from [Apple's developer downloads](https://developer.apple.com/download/all/) (free Apple Account), move it to Applications, open it once to accept the licence, then run `sudo xcode-select -s /Applications/Xcode.app`.
- macOS 26+ gets the Liquid Glass panel; macOS 15 gets a dark `NSVisualEffectView` panel. Tested on macOS 15, 26 and 27 on Apple silicon, and on macOS 26 on a virtual Intel Mac. [File an issue](https://github.com/dethok/tokenburn/issues) if something looks off.
- For Claude limits: a Claude subscription login through Claude Code. API-key users get cost estimates but no limits.
- For Codex limits (optional): Codex signed in with ChatGPT. Codex API-key users get cost estimates but no limits.

## What the menu bar shows

- A number: the percentage used of your Claude session limit (or your most-used limit when there is no session window). Without a Claude login it is your most-used Codex limit. It dims when the figure is more than 15 minutes old.
- "—": no current figure, for example right after a reset or when the first fetch failed. If a later fetch fails, the last number stays and dims.
- A flame: no limits to show (no Claude subscription login and no Codex limit data).

## Upgrading

1. `brew trust dethok/tap` (once; Homebrew now asks for this), then `brew update && brew upgrade tokenburn`. For a manual build: `git pull && bash build.sh`.
2. Quit TokenBurn and open it again.
3. If you use the iPhone widget, copy the widget script again (see below).
4. Check that Launch at Login is still ticked.

Costs will differ from 1.0.0, which used some wrong prices and counted some requests twice.

## Uninstalling

1. Untick Launch at Login, then quit TokenBurn.
2. `brew uninstall tokenburn`, and remove `/Applications/TokenBurn.app` if you linked it. For a manual build, delete `~/Applications/TokenBurn.app`.
3. Optional: delete its data folder, `~/Library/Application Support/TokenBurn` (1.0.0 used `ClaudeUsage` in the same place), and `tokenburn-status.json` in iCloud Drive → Scriptable if you used the widget.

## How cost is calculated

- Token counts from your own Claude Code and Codex logs, multiplied by the official API prices (checked 28 December 2026), using the price on the day of use. Web searches are included at $10 per 1,000.
- Archived Codex chats are included, and forked chats are counted once.
- Each request is counted once, even when the logs repeat it.
- The total is Claude plus Codex.
- Only logs still on disk count. Claude Code deletes them after 30 days by default (setting `cleanupPeriodDays`), so "All" rarely reaches further back for Claude.
- Left out: Claude Code runs some background requests it never writes to the logs. In our checks, sessions that had them came out about 5% below Claude Code's own figure.
- Codex logs don't record Fast mode, so Fast usage is priced at the standard rate, which is half or less of the real price.
- Models without a published price are shown as tokens, not dollars.
- It is an estimate, not a bill.
- It will not match Claude Code's `/cost`: that covers one session, while TokenBurn adds up every log on this Mac, plus Codex.

## Custom config folders

If you set `CLAUDE_CONFIG_DIR` or `CODEX_HOME` in a shell profile, an app started from Finder or at login does not see it. Set it for apps before launching TokenBurn:

```
launchctl setenv CLAUDE_CONFIG_DIR /path/to/claude-config
launchctl setenv CODEX_HOME /path/to/codex-home
```

Use exactly the same text as in your shell profile, including any trailing slash: Claude Code names its saved login after it. This lasts until you restart your Mac, so run it again after a reboot.

## Privacy

TokenBurn runs entirely on your machine. It talks only to `api.anthropic.com` and `chatgpt.com`, using your existing local Claude Code / Codex CLI logins — it never asks you to sign in separately. Cost calculations are computed locally by reading your own session logs (`~/.claude/projects/`, `~/.codex/sessions/`); your logs are never uploaded. There is no telemetry, no analytics, and no third-party server in the loop.

Apart from those requests, the one thing that leaves your Mac is the iPhone widget snapshot, and only if Scriptable's iCloud folder exists on this Mac. In that case the app writes `tokenburn-status.json` into it, and iCloud Drive syncs it. It contains your plan names, limit percentages and reset times, today's cost estimate for Claude and Codex and when it was worked out, the recent history of your usage percentages, and when the limits were last fetched. No tokens, logins, prompts or file names.

TokenBurn uses the same undocumented usage endpoints the official Claude Code and Codex CLIs use internally. These aren't a published, stable API — they can change or break without notice.

## Screenshots

Made-up data.

| Limits | Insights |
|---|---|
| ![Live Claude and Codex limits with pace tracking](screenshots/limits.png) | ![Spend insights by model](screenshots/insights.png) |

## iPhone widget

A home-screen widget mirroring the app's Limits view: a session ring with pace zone, plus weekly/per-model and Codex bars with pace deltas.

It works via [Scriptable](https://scriptable.app), a free iOS app. On each refresh, the Mac app writes a small snapshot JSON into Scriptable's iCloud folder; Scriptable reads that file and renders the widget. The phone never contacts any API; it only reads that file from your own iCloud Drive (see Privacy for what is in it).

**Setup:**

1. Install [Scriptable](https://apps.apple.com/app/scriptable/id1405459188) on your iPhone and open it once with iCloud enabled.
2. Save [TokenBurn.js](https://raw.githubusercontent.com/dethok/tokenburn/main/widget/TokenBurn.js) into iCloud Drive → Scriptable.
3. Add a Scriptable widget to your home screen and choose the `TokenBurn` script.

Small and medium widget sizes are both supported.
