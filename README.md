<p align="center">
  <img src="docs/assets/icon.png" width="104" alt="">
</p>
<h1 align="center">mustr</h1>
<p align="center">
  Run many coding agents on many tasks, and still know what each of them is doing.<br>
  Every task gets one folder with its code, its notes and its agents.<br>
  You work with it from the terminal or from a native macOS app.
</p>

<p align="center">
  <img src="docs/assets/hero.png" width="100%" alt="The mustr app. On the left, workspaces grouped by project, each with a dot and a count of what its agents do. On the right, Claude Code changing a pricing function, with Codex in the next tab.">
</p>
<p align="center"><sub>
  Claude Code speeds up a pricing function while Codex reviews the change in the next tab.
  Two other tasks wait for an answer, and one has finished.
</sub></p>

## Why

A coding agent is easy to start and easy to lose. With five of them running, the hard
questions stop being about code. Which branch is that one on? Which terminal tab had the
login bug? Did the third one finish, or has it waited ten minutes for me to approve a
command? Where is the plan it wrote yesterday?

mustr (as in *muster*: call everyone together and count them) answers all of these with
one rule: **a task is a folder**.

## A task is a folder

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/model-dark.svg">
  <img src="docs/assets/model-light.svg" width="100%" alt="The mustr command and the mustr app both read and write the same folder, ~/.mustr. In it, a project holds workspaces, and a workspace holds three folders: src with the code, docs with what the agents write down, and agents with the sessions that work there.">
</picture>

A **project** is a product: it names the repositories its tasks can use. A **workspace**
is one task in that project, and it always has the same three folders.

- **`src/` is the code.** A repository arrives as a git worktree on a branch named after
  the task, so five agents can change the same repository at once and never see each
  other's half-done work. Folders that are only read are linked in.
- **`docs/` is what the agents write down** that is not code: plans, findings, reviews,
  a ticket pulled from the tracker. It outlives the session, the next agent can read it,
  and you know where to look.
- **`agents/` is who works here**, by name: `main`, `review`. Each record pins a session,
  so opening an agent again continues its conversation, and a lock keeps one session
  from running twice.

A generated `AGENTS.md` at the top explains this layout, so an agent started in a
workspace puts code and notes in the right place without being told.

## The terminal and the app are the same thing

Both are front ends to those files. There is no daemon and no database: the command
reads and writes `~/.mustr`, and the app watches the folder and redraws. Make a workspace
in the terminal and it appears in the sidebar. Drag a tab in the app and
`mustr agent ls` lists the agents in the new order.

```console
$ cd "$(mustr w add checkout-latency -d 'Cut p95 of /checkout below 300 ms')"
$ mustr w src add-worktree api          # a worktree on branch checkout-latency
$ mustr w src add handbook              # a link to a shared folder
$ mustr a open --gui                    # Claude Code, in a tab of the app
$ mustr a open review -t codex --gui    # Codex, in the next tab
$ mustr
```
```text
  mustr · storefront / checkout-latency
  ────────────────────────────────────────────

  Cut p95 of /checkout below 300 ms

  sources    api       worktree  checkout-latency
             handbook  link      /Users/you/code/handbook
  agents     ● main    claude    running · pid 86321
             ● review  codex     running · pid 89968
  artifacts  findings.md
             review.md

  /Users/you/.mustr/projects/storefront/main/checkout-latency
```

Without `--gui` the agent opens right where you typed the command. Where you are is the
context: inside a workspace folder, commands act on that workspace, and `-p` and `-w`
point them elsewhere.

## Which agent needs you

<img src="docs/assets/sidebar.png" width="250" align="right" alt="The sidebar: checkout-latency with a blue dot and “2 working”, sso-okta and flaky-hold-test with orange dots and “1 waiting”, payout-retries with an orange dot and “1 done”, and three workspaces with grey dots.">

Each workspace has one dot.

- **Orange**: an agent there waits for your answer, or finished while you were looking
  elsewhere.
- **Blue**: agents are working, and none needs you.
- **Grey**: nothing new.

The line under the name counts them, `1 waiting, 2 done, 1 working`, and leaves out what
you have already seen. `⌘J` goes to the next orange workspace. The number on the Dock
icon is how many there are.

No two agents report what they do in the same way, so mustr reads each one differently.

| | How mustr knows |
|---|---|
| Claude Code | Hooks, passed to that one session. Your settings files are not touched. |
| Codex | It has no such hooks, so the app reads the spinner in its terminal title. |
| Cursor | Hooks in the workspace folder, and the notifications its terminal sends. |

<br clear="right">

<p align="center">
  <img src="docs/assets/waiting.png" width="100%" alt="Cursor asks whether it may run a command. Its tab and its workspace in the sidebar have turned orange.">
</p>
<p align="center"><sub>
  Cursor wants to run a command and asks first. Its tab and its workspace turn orange.
</sub></p>

## Agents can run it too

The app installs a skill for Claude Code, Codex and Cursor that teaches them the
command. So this is a prompt that works:

> Make a workspace for ticket TB-123 with a worktree of the backend, and put an agent to
> work there. Give it the ticket text.

The agent runs the same commands you would, and a new tab opens with another agent
already at work in its own worktree:

```bash
mustr w add tb-123 -p webapp -d "Fix login redirect"
mustr w src add-worktree backend -p webapp -w tb-123
mustr a open --gui -p webapp -w tb-123 -m "Fix the login redirect. Ticket TB-123: …"
```

<table>
  <tr>
    <td width="50%"><img src="docs/assets/question.png" alt="Claude Code asks which sign-in flows are needed before it plans anything."></td>
    <td width="50%"><img src="docs/assets/codex.png" alt="Codex has reviewed the change of another agent and saved the review to docs/review.md."></td>
  </tr>
  <tr>
    <td><sub>Claude Code asks before it plans. The workspace waits, in orange.</sub></td>
    <td><sub>Codex reviews another agent's change and leaves <code>docs/review.md</code>.</sub></td>
  </tr>
</table>

## Worktrees without the bookkeeping

Git ties a worktree to its repository by absolute paths on both sides, and they break
when a folder moves. mustr keeps them whole.

- Rename or move a workspace, and its worktrees are repaired in place.
- Remove a workspace, and it goes to mustr's trash with its worktrees. Restore brings it
  back as it was.
- Delete it for good, and the worktrees are removed through git. The branches stay.

## How it is built

- **A Rust library does everything.** The `mustr` binary is a thin
  [clap](https://github.com/clap-rs/clap) front end that prints what the library
  assembles. About 6,800 lines.
- **The app is AppKit**, about 4,300 lines of Swift with no SwiftUI and no Xcode project:
  a shell script calls `swiftc`. It reaches the library through one C function that
  takes JSON and returns JSON, so there is a single surface to keep stable and to test.
- **Terminals are [libghostty](https://github.com/ghostty-org/ghostty)**, embedded. They
  draw with Metal and read your Ghostty config.
- **State is TOML files**, written atomically. The app follows them with FSEvents.
  Nothing else remembers anything, which is why the terminal and the app cannot
  disagree.
- **228 tests**: the library, the command run end to end against throwaway folders, and
  the C interface. Debug builds of the app take a script that clicks, types, drags,
  reads the terminal and takes screenshots. The pictures on this page were made with it,
  with real agents at work on sample repositories.
- **mustr is built in mustr.** The agents that write it run in a mustr workspace, and
  install each new build over the app they are running in.

## Install

You need a Mac with Apple silicon, macOS 14 or later, the Command Line Tools and
[rustup](https://rustup.rs). Xcode is not needed.

```bash
git clone https://github.com/CrazyPit/mustr && cd mustr
macos/install.sh
```

This builds the app into `/Applications`, links the command to `~/.local/bin/mustr`,
and installs the skill for the agents you have. For the command alone, run
`cargo xtask install`.

Then:

```bash
mustr project add webapp
mustr src add ~/code/backend -p webapp
mustr w add first-task -p webapp
```

The agents themselves are not part of mustr. Install the ones you use:
[Claude Code](https://claude.com/claude-code), [Codex](https://github.com/openai/codex)
or [Cursor](https://cursor.com/cli).

## More

- [The command line](docs/cli.md): a walk through a working day, and every command.
- [The app](docs/app.md): keys, tabs, the sidebar, themes.

## Status

A personal tool in daily use, at version 0.1. It is shaped by one person's way of
working, and it changes without notice. The app is not notarized, so macOS asks for
permission the first time it starts.

[MIT](LICENSE)
