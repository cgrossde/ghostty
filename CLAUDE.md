@AGENTS.md

# Local fork

This checkout is a personal build of Ghostty, installed as /Applications/Ghostty.app. Upstream's guide above is imported unchanged. Local notes live here so upstream merges never conflict with them.

## Branches

`local` is the installed branch. Only merges and local tooling (`local-build.sh`, this file) are committed on it directly. It is built from these sources:

- `upstream/main`: Ghostty itself. Merged automatically.
- `adrum/next`: Quick Terminal tabs (PR ghostty-org/ghostty#9857) plus adrum's fixes. This is third-party code: merge it only through `./local-build.sh tabs`, which shows the new commits, files outside the Quick Terminal UI, and sensitive API use, then asks the user. Zig, build-file, entitlement and plist changes from it deserve a real read.
- Our feature branches on `origin` (cgrossde/ghostty), merged in the order of `FEATURES` in `local-build.sh`. Each has its own worktree:
  - `feat/qt-sidebar` (../ghostty-qt-sidebar): tab bar as a resizable left sidebar, shown only with 2+ tabs, iTerm-style rows. Config: `quick-terminal-tab-bar-position = top|left`.
  - `feat/qt-tab-activity` (../ghostty-qt-activity), stacked on the sidebar branch: per-tab agent activity. The first two commits are witt-bit's (OSC 7501 program status, reviewed); the last is ours.
  - `feat/scrollback-restore` (../ghostty-scrollback): restores each split's recent output after a relaunch. On quit, each running job's last screen is kept, the job gets SIGHUP (never the shell), then the history up to its command line, that screen and its exit output are saved under Application Support (`<uuid>.vt` plus a `<uuid>.json` sidecar) and replayed below a `── restored HH:mm ──` divider. If the job was hung up and printed a Claude Code or omp resume hint, a centred Resume pill offers `<tool> [--worktree <name>] --resume <uuid>`; Enter, paste or × dismisses it. A restored split shows `<folder> | <old title>` until used. Untouched splits are saved verbatim, so repeated relaunches are stable. Pure logic is in `ScrollbackSnapshot.swift` and `SurfaceTitle.swift`, core in `src/termio/scrollback.zig`. Follows `window-save-state`.
  - `fix/links` (../ghostty-mouse): link clicks like iTerm2. Expands `~/`, drops a trailing `:line[:col]`, opens a bare word under the cursor when it names an existing path, and with cmd held detects and opens links even while a program (Claude Code, omp) captures the mouse.
  - `feat/qt-drag-autohide` (../ghostty-qt-drag): with `quick-terminal-autohide`, the Quick Terminal stays up while the mouse button is held after it loses focus (a drag from Finder) and while the Dock has focus (a Downloads stack). A drop on it keeps it and refocuses it; otherwise it hides on mouse-up, a click outside, or another app activating.

Feature work goes on a feature branch in its worktree: commit, `git push origin <branch>`, then `./local-build.sh update` on `local` to merge it. A new feature gets a new branch off `local`, pushed and added to `FEATURES`. Keep each branch a few commits that each do one thing; the user prefers squashing fix-ups before they land.

Every feature branch still contains history from `local` (old commits of `local-build.sh` or this file, and merges of `upstream/main`); `feat/scrollback-restore` and `fix/links` branch from `local` after the activity merge. Before offering a branch upstream or to adrum, rebase only its feature commits: onto `adrum/next` when they touch the Quick Terminal tabs, otherwise onto `upstream/main`.

## Build and install

`./local-build.sh [update|tabs|build|install|release]`; no argument runs update, build, install. The script header documents each step. It picks the Homebrew Zig matching `build.zig.zon` and fetches the Metal toolchain when missing.

`release` notarizes the current build of a clean, pushed `local` and, after asking, publishes it: the zip goes to a release in the public `cgrossde/Releases` repo and `local-cask.rb.tmpl` becomes `Casks/ghostty-fork.rb` in `cgrossde/homebrew-tap`. The dotfiles (`~/.dotfiles`) install Ghostty from that cask. Credentials come from `~/.config/apple-release.env`, shared with the other release scripts.

Installing quits the running Ghostty, often the terminal the user is working in. Ask before running `install`. Signing uses the "Developer ID Application" identity so the Accessibility grant for the global `alt+space` keybind survives rebuilds. Sparkle auto-update is off (`SUEnableAutomaticChecks` in `macos/Ghostty-Info.plist`) so it never replaces this build.

## Activity feature design

Tabs show a status line from OSC 7501 (oh-my-pi's `omp` sends idle/working/blocked/done/error) and fall back to OSC 9;4 progress (Claude Code: working, then done inferred after 3s quiet, error from state 2). done/error stay until the user has seen the tab, because omp keeps `done` set until the next turn.

`QuickTerminalTabManager` owns all activity tracking: it observes `controller.$surfaceTree` and `.quickTerminalDidChangeVisibility`. Keep `QuickTerminalController` free of `tabManager` calls in `surfaceTreeDidChange` and `animateIn`: the manager's init selects its first tab, which sets `surfaceTree`, so reading the lazy `tabManager` from there re-runs its initializer and recurses until PTYs run out.

## Debugging

- Crash reports: `~/.local/state/ghostty/crash/*.ghosttycrash` (Sentry envelope with a minidump), not DiagnosticReports.
- Symbolized backtrace: run `macos/build/ReleaseLocal/Ghostty.app/Contents/MacOS/ghostty` under `lldb` with `target symbols add macos/build/ReleaseLocal/Ghostty.app.dSYM`, then `thread select 1` and `bt 80`. Keep logs in `local-debug/` (git-excluded).
- Use `/usr/bin/log`: in zsh, `log` is a builtin.
