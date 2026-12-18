# The macOS app

A native window over the same files the command works on: workspaces on the left, the
agents of the selected one on the right. The two stay interchangeable. The app calls the
`mustr` library and starts agents with `mustr agent open`; whatever you do from the
command line shows up in the window at once.

![The same window in four of the eight themes](assets/themes.png)

## Install

```bash
macos/install.sh    # rebuild and reinstall: the app, the command, the agents' skill
macos/dmg.sh        # macos/build/mustr-<version>.dmg, to install by dragging
macos/build.sh      # only macos/build/mustr.app
```

Building needs the Command Line Tools and rustup, no Xcode; Apple silicon only. The app
goes to `/Applications`. Each time it starts from there it runs `mustr setup`, which
links the command to `~/.local/bin/mustr` (have that on your `PATH`) and the skill into
`~/.claude`, `~/.codex` and `~/.cursor`, if you use them. Links follow the app, and files
of your own are left alone. The image is not notarized: on another Mac allow the first
start in System Settings → Privacy & Security.

## Open an agent in the app from the terminal

```bash
mustr agent open --gui -w login-bug -m "Fix the login redirect"
```

It opens in a tab in the background; if the app is closed, it starts. The skill teaches
agents to do the same, so you can ask one to set up a workspace for a ticket and put
another agent to work there.

## Keys

| Keys | |
|---|---|
| `⌘N` · `⇧⌘N` · `⇧⌘O` | new workspace · new project · add a source folder |
| `⌘1`…`⌘9` · `⌥⌘↑` `⌥⌘↓` | go to a workspace · previous / next |
| `⌘J` | next workspace that waits for you or has finished |
| `⌘↩` · `⌘W` · `⌘T` | open the agent · close it · add another agent |
| `⇧⌘]` · `⌘B` · `⌘,` | next agent · toggle the sidebar · settings |

## What the dots mean

A workspace's dot is orange when an agent there waits for you or finished while you were
elsewhere, blue when agents only work, and grey otherwise. The line under the name counts
them: `1 waiting, 2 done, 1 working`. What you have seen is not counted. The number on
the Dock icon is that of the orange workspaces.

Claude reports its state through hooks that `mustr agent open --track` passes for that
session only; your settings files are not touched. Codex shows it in the title of its
terminal, so that works only in the app, and not if you changed `tui.terminal_title`.
Cursor reports through `.cursor/hooks.json` in the workspace folder, which the app adds
to; it runs nothing for agents started outside mustr. Cursor tells that it waits for you
only while its tab is not in focus: walk away from a question, and it looks like work.

## Tabs and agents

The tabs are the workspace's agents, and the buttons on the right add one. Drag a tab to
move it: the order is kept in the agent records (`agents/<name>.toml`), so
`mustr agent ls` follows it. A tab's menu removes its agent from the workspace and copies
its id. `⌘W` only stops the agent and keeps its tab.

Agents are looked up on `PATH`, then where their installers put them: `~/.local/bin`,
inside the Codex app, and among the Cursor app's data.

Agents live inside the app: closing or hiding the window leaves them running, quitting
stops them, so `⌘Q` offers to hide first. Stopped sessions resume the next time you open
them.

## The sidebar

A project of one workspace can be shown as just that: right-click the project and choose
Single Workspace. It becomes a single entry under the project's name; the same item in
its menu turns the mode off.

Double-click a name to change it in place: an agent's in its tab, a project's or a
workspace's in the sidebar. Return saves, Escape gives up. Projects and workspaces keep
their folder, and only show another name (`title` in their manifests): sessions are tied
to the path. The command line goes by the folder and lists the shown name next to it.
The arrow by a project's name folds its workspaces away.

Drag projects and workspaces in the sidebar to arrange them. A workspace stays in its
project. The order is kept in `project.toml` and `workspace.toml`, so `mustr project ls`
and `mustr w ls` follow it; new ones go last.

## Themes and terminals

Settings hold the theme, and whether going to a workspace or a tab starts its agent.
Claude follows the theme (`"theme": "auto"`, for that session only), unless your own
Claude theme is a special one.

Terminals are rendered by libghostty and read your Ghostty config, except for the
colours, which come from the theme.

## Source layout

- `ffi/`: the library behind one C function that takes and returns JSON.
- `macos/Sources/`: AppKit, no SwiftUI. Only `GhosttyRuntime.swift` and
  `TerminalView.swift` touch libghostty, whose embedding API is unstable; the build is
  pinned in `macos/scripts/fetch-ghostty.sh`.
- `macos/Sources/TestDriver.swift`: debug builds can be driven by a script (click, type,
  drag, read the terminal, take a screenshot), which is how the app is tested end to end
  on a separate data folder.
