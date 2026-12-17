<div align="center">

# `mustr`

**A command center for coding-agent work.**

One CLI to organize projects, git worktrees, and AI coding-agent sessions —
so you can run many agents across many tasks without losing the thread.

![status](https://img.shields.io/badge/status-WIP-f5a623?style=flat-square)
![rust](https://img.shields.io/badge/Rust-2024-dea584?style=flat-square&logo=rust&logoColor=white)
![interface](https://img.shields.io/badge/CLI-first-4c8bf5?style=flat-square)

</div>

```text
  mustr · webapp / login-bug
  ────────────────────────────────────────────
  Fix login redirect after timeout

  sources    backend  worktree  login-bug
             shared   link      ~/notes
  agents     ● main   claude    running · pid 4217
             ○ review codex     idle
  artifacts  design.md
             plan.md

  ~/.mustr/projects/webapp/main/login-bug
```

> [!NOTE]
> Early but usable. `mustr` is **CLI-first**; a GUI will layer on the same
> library later, which is why every command's data is assembled in the library
> and only *rendered* by the CLI.

---

## ✨ Why

Running coding agents at scale gets messy fast: which branch is this agent on,
which task was that session about, is that one still running? `mustr` gives every
task its own **workspace** — an isolated folder with its own git worktrees, its
own docs, and its own named agent sessions that resume exactly where you left off.

| | |
|---|---|
| 🗂️ **Workspaces per task** | Each task gets isolated git worktrees + a scratch area, scaffolded automatically. |
| 🤖 **Agents that resume** | `claude`, `codex`, `cursor` — sessions are pinned and resumed; a pid lock blocks double-launches. |
| 🌳 **Worktrees, handled** | Materialize a repo as a worktree (branch per workspace) or a dir as a symlink — and they're repaired/cleaned on move & delete. |
| 🧭 **Context from your cwd** | No hidden "current" state — where you `cd` *is* the context. Override with `-p` / `-w`. |
| 👀 **One glance** | Bare `mustr` prints a context-aware overview: projects, workspaces, live agents. |

---

## 🚀 Quick start

```bash
cargo xtask install          # build + test, then copy the binary to ~/bin/mustr
mustr project add webapp     # create your first project
mustr                        # see where you are
```

> [!TIP]
> Make sure `~/bin` is on your `PATH`. Most subcommands have short aliases:
> `p` project · `w` workspace · `src` source · `a` agent.

---

## 📖 A day with `mustr`

A walk through the whole flow — create a project, wire up code, spin up tasks,
and turn agents loose.

### 1 · Start a project

```console
$ mustr project add webapp
Created project webapp
```

Everything hangs off a project. They live under `~/.mustr/projects/`.

### 2 · Register your code as **sources**

A source is just a directory (a git repo or a plain folder) you'll pull into
workspaces later. How it's brought in — symlink or worktree — is your choice at
materialization time, not fixed at registration.

```console
$ mustr src add ~/code/backend            # a git repo
Added source backend -> /Users/you/code/backend

$ mustr src add ~/notes shared
Added source shared -> /Users/you/notes
```

> [!NOTE]
> Sources are just a registry — your real repos and dirs are never touched.

### 3 · Spin up a **workspace** per task

```console
$ mustr w add login-bug -d "Fix login redirect after timeout"
Created workspace login-bug in webapp             # (this line is on stderr)
/Users/you/.mustr/projects/webapp/main/login-bug  # the path, on stdout

$ cd "$(mustr w add login-bug)"   # so creates are cd-able: path on stdout, message on stderr
```

Anything that creates something with a path prints that **full path on stdout**
(messages go to stderr), and `mustr w path <slug>` prints it without creating —
so `cd "$(…)"` always works.

Each workspace is scaffolded with `src/` (your code), `docs/` (artifacts), and
`agents/` (sessions) — plus an `AGENTS.md` so any agent you launch knows the layout.

### 4 · Materialize sources into it

You choose how each source lands in `src/`: a **symlink** (share the directory)
or a **worktree** (an isolated git branch named after the workspace).

```console
$ mustr w src add-worktree backend    # git worktree on branch login-bug
Added worktree backend on login-bug

$ mustr w src add shared              # symlink the shared notes dir
Linked shared

$ mustr w src add --all               # symlink every registered source
```

Found a bug in a dependency you didn't register? Attach it ad-hoc by path and
patch it on its own branch:

```console
$ mustr w src add-worktree ~/code/some-lib
Added worktree some-lib on login-bug
```

### 5 · Launch **agents**

```console
$ mustr a open                    # default agent `main` (kind: claude)
starting claude 'main'

$ mustr a open review -t codex    # a second agent, this one codex
starting codex 'review'
```

`mustr` pins each agent's session id and **resumes** it next time you open it —
and refuses to open one that's already running.

### 6 · See everything at a glance

```console
$ mustr
```
```text
  mustr · webapp / login-bug
  ────────────────────────────────────────────
  Fix login redirect after timeout

  sources    backend  worktree  login-bug
             shared   link      ~/notes
  agents     ● main   claude    running · pid 4217
             ○ review codex     idle
  artifacts  design.md

  ~/.mustr/projects/webapp/main/login-bug
```

### 7 · Manage agents across the project

```console
$ mustr a ls -p                   # every agent in the project
$ mustr a close review            # SIGTERM a running one (-f = SIGKILL)
Closed agent review (pid 4220)
```

> [!TIP]
> `a ls` shows the *cwd workspace*; `-p` widens it to the whole project. You can
> address any agent by the path the list prints: `mustr a close login-bug/review`.

### 8 · Wrap up

```console
$ mustr w rm login-bug            # -> trash (reversible)
Moved login-bug to trash

$ mustr w purge -y                # empty the trash for good
Purged 1 workspace
```

---

## 🧱 The model

```text
project         webapp
└─ workspace    login-bug                one per task
   ├─ src/      worktrees + symlinks  ◄── materialized from sources
   ├─ docs/     artifacts
   └─ agents/   claude · codex · cursor
```

- **project** — top-level container (`~/.mustr/projects/<project>/`).
- **workspace** — one task, in the project's `main/` folder. Removed ones wait in
  `trash/` next to it.
- **source** — an external repo/dir registered on the project.
- **mount** — a source materialized into a workspace's `src/` (worktree or symlink).
- **agent** — a named coding-agent session living in a workspace.

---

## 🧭 Context

Context comes from your **working directory**: run a command from inside
`~/.mustr/projects/<project>/…` and it targets that project (and workspace, if
you're in one). When the cwd is outside every project, commands fall back to a
configured **default project** — set it with `mustr project default <slug>`.

So a project is resolved in this order: an explicit `-p`, then the cwd project,
then the default project.

| Override | Meaning |
|---|---|
| `-p, --project <slug>` | Act on another project (`a`: bare `-p` = the cwd project) |
| `-w, --workspace <slug>` | Act on another workspace |
| `mustr project default <slug>` | Set the fallback project for when you're outside any project |
| `mustr path <slug>` | Print a workspace path, e.g. `cd "$(mustr path login-bug)"` |

Listings mark the current project/workspace with `★`.

---

## 📚 Command reference

<details>
<summary><b>project</b> — top-level containers (alias <code>p</code>)</summary>

```bash
mustr project add <name>
mustr project list                 # alias: ls
mustr project rename <slug> <new>
mustr project rm <slug> --yes
mustr project default <slug>       # fallback project when outside any project
mustr project default              # show it (--unset to clear)
mustr project single <slug>        # limit it to the one workspace it has (--off to lift)
```

Small projects often need just one workspace. In single workspace mode `mustr`
refuses to add a second one, or to bring one back from the trash, and the app shows
the project and its workspace as one entry. It can be turned on while the project has
exactly one workspace outside the trash.
</details>

<details>
<summary><b>source</b> — register external repos & dirs (alias <code>src</code>)</summary>

```bash
mustr source ls                     # `(git)` marks repos that can be worktrees
mustr src add /path/to/dir [slug]   # a git repo or a plain dir, undifferentiated
mustr src rename backend api        # alias: mv
mustr src rm backend                # entry only; the real repo/dir is untouched
```
</details>

<details>
<summary><b>workspace</b> — one folder per task (alias <code>w</code>)</summary>

```bash
mustr w add dark-mode -d "Add dark theme toggle"   # alias: w a; prints the new path
mustr w path dark-mode              # print a workspace's full path (no creation)
mustr w ls                          # trash hidden
mustr w ls --all                    # include trash
mustr w grep login                  # search slug + description
mustr w rename dark-mode dark-theme # rename slug
mustr w rename dark-mode -d "..."   # set description
mustr w rm dark-mode                # -> trash (reversible)
mustr w restore dark-mode           # and back
mustr w rm dark-mode --permanent    # bypass the trash
mustr w purge dark-mode -y          # delete one from the trash
mustr w purge -y                    # empty trash
```

**Materializing sources** into a workspace's `src/`:

The target of a `w src` command is a registered source slug **or** a raw path
(ad-hoc, not registered):

```bash
mustr w src add backend                  # symlink (alias: add-dir)
mustr w src add-worktree backend         # git worktree on branch <workspace>
mustr w src add-worktree backend --branch x --base-branch main
mustr w src add-worktree ~/code/some-lib # ad-hoc: attach a path not registered
mustr w src create-worktree backend      # convert an existing symlink -> worktree
mustr w src add --all                    # symlink every registered source
mustr w src ls
mustr w src rm backend -f                # -f force-removes a dirty worktree
```
</details>

<details>
<summary><b>agent</b> — coding-agent sessions (alias <code>a</code>)</summary>

```bash
mustr a o                   # open the default agent `main` (o = open)
mustr a o review            # a second agent in the same workspace
mustr a o x -t codex        # set kind for a new agent (-t/--type)
mustr a ls                  # agents in the cwd workspace (ws/slug + status)
mustr a ls -p               # widen to every agent in the project
mustr a ls -a               # only running agents (--active)
mustr a close review        # terminate a running agent (SIGTERM; -f = SIGKILL)
mustr a close login-bug/review   # address any agent by its `a ls` path
mustr a mv main review      # rename
mustr a rm review -f        # remove the record, stopping the agent if it runs
```

Kinds: `claude`, `codex`, `cursor`. A new agent's kind defaults to the project's
`default_agent`, then the global one, else `claude`; an existing agent keeps its
own kind. An agent address is `[ws/]slug` — a bare slug uses the cwd (or
`-w`) workspace, a prefixed one targets any workspace in the project.
</details>

<details>
<summary><b>config</b> — global settings (<code>~/.mustr/config.toml</code>)</summary>

```bash
mustr config                          # list all keys and values
mustr config default_agent codex      # set
mustr config default_agent            # get
mustr config default_agent --unset    # revert to default
```

| Key | Values | Effect |
|-----|--------|--------|
| `default_agent` | `claude`·`codex`·`cursor` | Fallback kind for `agent open` when `--type` and the project both omit it |
</details>

---

## 🌳 How worktrees are handled

When you materialize a git source, `mustr` creates a worktree checked out on a
branch named after the workspace. The tricky part is keeping git's two-way
worktree link intact as workspaces move around — `mustr` does it for you:

- **move / rename** a workspace → worktree links are **repaired** in place.
- **permanent delete** → worktrees are **removed** via git (the branch is kept).
- soft-delete to trash is reversible; the worktree comes back with the workspace.

---

## 🖥️ macOS app

A native window over the same data: workspaces on the left, the selected one's
agent on the right. Everything stays interchangeable with the CLI — the app calls
the `mustr` library and launches agents with `mustr agent open`.

```bash
macos/install.sh    # rebuild and reinstall: the app, the command, the agents' skill
macos/dmg.sh        # macos/build/mustr-<version>.dmg, to install by dragging
macos/build.sh      # only macos/build/mustr.app
```

Building needs the Command Line Tools and rustup, no Xcode; Apple silicon only. The
app goes to `/Applications`. Each time it starts from there it runs `mustr setup`,
which links the command to `~/.local/bin/mustr` (have that on your `PATH`) and the
skill into `~/.claude`, `~/.codex` and `~/.cursor`, if you use them. Links follow the
app, and files of your own are left alone. The image is not notarized: on another
Mac allow the first start in System Settings → Privacy & Security.

Everything done from the command line shows up in the app at once. To open an agent
in the app rather than in your terminal:

```bash
mustr agent open --gui -w login-bug -m "Fix the login redirect"
```

It opens in a tab in the background; if the app is closed, it starts. The skill
teaches agents to do the same, so you can ask one to set up a workspace for a ticket
and put another agent to work there.

| Keys | |
|---|---|
| `⌘N` · `⇧⌘N` · `⇧⌘O` | new workspace · new project · add a source folder |
| `⌘1`…`⌘9` · `⌥⌘↑` `⌥⌘↓` | go to a workspace · previous / next |
| `⌘J` | next workspace that waits for you or has finished |
| `⌘↩` · `⌘W` · `⌘T` | open the agent · close it · add another agent |
| `⇧⌘]` · `⌘B` · `⌘,` | next agent · toggle the sidebar · settings |

A workspace's dot is orange when an agent there waits for you or finished while you
were elsewhere, blue when agents only work, and grey otherwise. The line under the name
counts them: `1 waiting, 2 done, 1 working`. What you have seen is not counted. The
number on the Dock icon is that of the orange workspaces.

Claude reports its state through hooks that `mustr agent open --track` passes for that
session only; your settings files are not touched. Codex shows it in the title of its
terminal, so that works only in the app, and not if you changed `tui.terminal_title`.
Cursor reports through `.cursor/hooks.json` in the workspace folder, which the app adds
to; it runs nothing for agents started outside mustr. Cursor tells that it waits for you
only while its tab is not in focus: walk away from a question, and it looks like work.

The tabs are the workspace's agents, and the buttons on the right add one. Drag a
tab to move it: the order is kept in the agent records (`agents/<name>.toml`), so
`mustr agent ls` follows it. A tab's menu removes its agent from the workspace and copies its id.
`⌘W` only stops the agent and keeps its tab.

Agents are looked up on `PATH`, then where their installers put them: `~/.local/bin`,
inside the Codex app, and among the Cursor app's data.

A project of one workspace can be shown as just that: right-click the project and
choose Single Workspace. It becomes a single entry under the project's name; the same
item in its menu turns the mode off.

Double-click a name to change it in place: an agent's in its tab, a project's or a
workspace's in the sidebar. Return saves, Escape gives up. Projects and workspaces keep
their folder, and only show another name (`title` in their manifests): sessions are tied
to the path. The command line goes by the folder and lists the shown name next to it.
The arrow by a project's name folds its workspaces away.

Drag projects and workspaces in the sidebar to arrange them. A workspace stays in its
project. The order is kept in `project.toml` and `workspace.toml`, so `mustr project ls`
and `mustr w ls` follow it; new ones go last.

Settings hold the theme, and whether going to a workspace or a tab starts its agent.
Claude follows the theme (`"theme": "auto"`, for that session only), unless your own
Claude theme is a special one.

Terminals are rendered by libghostty and read your Ghostty config, except for the
colours, which come from the theme. Agents
live inside the app: closing or hiding the window leaves them running, quitting
stops them, so `⌘Q` offers to hide first. Stopped sessions resume the next time
you open them.

- `ffi/` — the library behind one C function that takes and returns JSON.
- `macos/Sources/` — AppKit, no SwiftUI. Only `GhosttyRuntime.swift` and
  `TerminalView.swift` touch libghostty, whose embedding API is unstable; the
  build is pinned in `macos/scripts/fetch-ghostty.sh`.

---

## 🛠️ Develop

```bash
cargo test          # run the suite
cargo run -- p ls   # run from source
cargo xtask install # test, build --release, copy to ~/bin/
```

Architecture: a `mustr` **library** holds all the logic and assembles data
(projects, workspaces, agents, the status overview); the **binary** is a thin
clap front-end that renders it. That split is what lets a future GUI reuse
everything underneath.
