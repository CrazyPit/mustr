<p align="center">
  <img src="docs/assets/a-roll.svg" width="100%" alt="mustr: a roll call for your coding agents. A roll lists five agents in their workspaces: two working, one waiting for you, one done, one idle.">
</p>

**Any number of repos per task.** A workspace takes two repositories, or five, or none.
Each arrives as a git worktree or as a plain link. Worktrees are an option here, not the
thing the tool is built around.

**An agent can call the roll.** The window draws what the `mustr` command writes, so one
agent can make workspaces, attach repositories and put other agents to work in new tabs.
The recording below is a single prompt.

**Terminal and native macOS app, one set of files.** Use whichever is closer. They
cannot disagree, because neither keeps anything to itself.

<p align="center">
  <img src="docs/assets/demo.gif" width="100%" alt="A recording of the mustr app. An agent is given three tickets in one prompt. It creates three workspaces, which appear in the sidebar one by one, and starts an agent in each. The sidebar shows two of them working and one waiting for an answer.">
</p>
<p align="center"><sub>
  One prompt, three tickets. The agent in <code>triage</code> makes three workspaces, gives each the
  repos it touches and starts Claude Code twice and Cursor once.<br>
  Recorded in one take with real agents on sample repositories. Pauses are shortened.
</sub></p>

## How the work is laid out

Three levels, and each is a folder you can open: a project, the tasks in it, and what
one task holds.

<img src="docs/assets/p1-projects.svg" width="100%" alt="A project is a product and its repos. The project storefront names three repositories: api, web and handbook. The project ledger names one. The project dotfiles has no repository and is a single workspace.">

A **project** is one product you work on. It names the repositories that product is made
of, wherever they are on disk, and every task in the project can pull from them. One
repository can serve several projects.

```console
$ mustr project add storefront
$ mustr src add ~/code/storefront-api api -p storefront
$ mustr src add ~/code/storefront-web web -p storefront
$ mustr src add ~/code/handbook       handbook -p storefront
```

Not everything is that big. A project for your dotfiles needs no repository list and no
task list, so it can be switched to a single workspace, and then the sidebar shows it as
one row.

<br>

<img src="docs/assets/p2-project.svg" width="100%" alt="Inside a project: the folder main holds the open tasks that the sidebar shows, and the folder trash holds finished ones with their notes and sessions kept. mustr w rm moves a task to the trash and mustr w restore brings it back.">

A project holds **workspaces**, one per task. The open ones live in `main/`, and that is
the list in the sidebar.

A finished task is not deleted. `mustr w rm` moves it to `trash/` whole: the notes the
agents wrote, the records of their sessions, the worktrees. It leaves the sidebar and
stays on disk, so the trash is the project's history. When someone asks in three months
why the rounding changed, the answer is still there.

```console
$ mustr w rm sso-okta             # out of the sidebar, into trash/
$ mustr w ls --all                # open tasks, and everything that came before
$ mustr w restore sso-okta        # back as it was, worktrees repaired
$ mustr w purge sso-okta -y       # gone for good; the branches stay in git
```

<br>

<img src="docs/assets/p3-task.svg" width="100%" alt="One task is three folders. src holds the code, from any number of repos, as worktrees or plain links. docs holds what the agents write down. agents holds named sessions that resume where they stopped. AGENTS.md tells every agent this layout.">

A workspace always has the same three folders, and each exists for a reason.

- **`src/` keeps tasks apart.** A repository arrives as a git worktree on a branch named
  after the task, so five agents can change the same repository and never see each
  other's half-done work. A repository that is only read arrives as a link. A task with
  no code at all is fine.
- **`docs/` keeps what was learned.** Plans, findings, reviews, a ticket pulled from the
  tracker. It sits next to the code and outside every repository, so it never ends up in
  a commit by accident, and the next agent can read it.
- **`agents/` keeps the conversations.** Each agent has a name, `main` or `review`, and
  a record that pins its session. Open it again tomorrow and it continues where it
  stopped. A lock keeps one session from running twice.

A generated `AGENTS.md` at the top explains this layout, so an agent started in a
workspace puts code and notes in the right place without being told.

Tools for running agents in parallel usually treat a task as one git worktree of one
repository. Here a wrong total on the cart page, which is a bug in two repositories at
once, is still one task:

```console
$ mustr w add cart-total-bug -d "Cart page total differs from what the API charges"
$ mustr w src add-worktree api        # a worktree, on branch cart-total-bug
$ mustr w src add-worktree web        # another repository, same branch name
$ mustr w src add handbook            # a plain link: read, never branched
```

<p align="center">
  <img src="docs/assets/shot-multirepo.png" width="100%" alt="Claude Code in the workspace cart-total-bug. The header shows two worktrees, api and web, both on branch cart-total-bug. The agent reads code in both repositories and runs both test suites.">
</p>
<p align="center"><sub>
  One agent, one task, two repositories. The header names both worktrees.
</sub></p>

## Which agent needs you

<img src="docs/assets/sidebar.png" width="240" align="right" alt="The sidebar of the app. triage has an orange dot and “1 done”, cart-total-bug and checkout-latency have blue dots and “1 working”, and flaky-hold-test has an orange dot and “1 waiting”.">

With five agents running, the hard questions are not about code. Did the third one
finish, or has it waited ten minutes for me to approve a command?

Each workspace answers with one dot.

- **Orange**: an agent there waits for your answer, or finished while you looked
  elsewhere.
- **Blue**: agents are working and none needs you.
- **Grey**: nothing new.

The line under the name counts them, `1 waiting, 2 done, 1 working`, and leaves out what
you have already seen. `⌘J` jumps to the next orange workspace. The number on the Dock
icon is how many there are.

No two agents report their state the same way, so mustr reads each differently.

| | How mustr knows |
|---|---|
| Claude Code | Hooks, passed to that one session. Your settings files are not touched. |
| Codex | It has no such hooks, so the app reads the spinner in its terminal title. |
| Cursor | Hooks in the workspace folder, and the notifications its terminal sends. |

<br clear="right">

## Hand the roll call to an agent

The app installs a skill for Claude Code, Codex and Cursor that teaches them the
`mustr` command. From then on this is a prompt that works:

> Three tickets came in overnight. Give each one its own workspace in storefront, with
> worktrees of the repos it touches, and put an agent to work on it.

The agent runs what you would have typed, three times over:

```bash
mustr w add flaky-hold-test -p storefront -d "test_hold_expires fails one run in twenty"
mustr w src add-worktree api -p storefront -w flaky-hold-test
mustr a open --gui -t cursor -p storefront -w flaky-hold-test -m "Ticket: … Done when: …"
```

Each new agent gets a brief with the goal and the way to check it, because it knows
nothing of the conversation that started it.

<p align="center">
  <img src="docs/assets/shot-waiting.png" width="100%" alt="Cursor in the workspace flaky-hold-test asks whether it may run a command. Its tab and its workspace in the sidebar are orange.">
</p>
<p align="center"><sub>
  Cursor, started by another agent, asks before it runs a command. Its tab and its row turn orange.
</sub></p>

<p align="center">
  <img src="docs/assets/shot-summary.png" width="100%" alt="The first agent reports what it told the three agents and where their changes may conflict.">
</p>
<p align="center"><sub>
  The agent that handed out the work reports what it asked for and where two branches may collide.
</sub></p>

## The same roll from the terminal

There is no daemon and no database. The command reads and writes `~/.mustr`, and the app
watches that folder and redraws. Make a workspace in the terminal and it appears in the
sidebar. Drag a tab in the app and `mustr agent ls` lists the agents in the new order.

```console
$ mustr w ls -p storefront
```
```text
  workspaces · storefront

    triage            Sort what came in overnight                                   5 minutes ago
  ★ cart-total-bug    Cart page total differs from the API charge after a discount  4 minutes ago
    checkout-latency  p95 of /checkout: 550 ms -> 300 ms                            4 minutes ago
    flaky-hold-test   test_hold_expires fails one run in twenty                     4 minutes ago

  4 workspaces
```

Without `--gui` an agent opens right where you typed the command, so mustr works over
ssh and in any terminal you already like.

## How it is built

- **A Rust library does everything.** The `mustr` binary is a thin
  [clap](https://github.com/clap-rs/clap) front end. About 6,800 lines.
- **The app is AppKit**, about 4,300 lines of Swift with no SwiftUI and no Xcode project.
  It reaches the library through one C function that takes JSON and returns JSON.
- **Terminals are [libghostty](https://github.com/ghostty-org/ghostty)**, embedded. They
  draw with Metal and read your Ghostty config.
- **State is TOML files**, written atomically and followed with FSEvents.
- **228 tests**: the library, the command run end to end against throwaway folders, and
  the C interface. Debug builds of the app take a script that clicks, types, drags,
  reads the terminal and records the window. The recording on this page was made
  with it.
- **mustr is built in mustr.** The agents that write it run in a mustr workspace and
  install each new build over the app they are running in.

## Install

<img src="docs/assets/icon.png" width="104" align="right" alt="The mustr app icon: a terminal prompt with a moustache.">

You need a Mac with Apple silicon, macOS 14 or later, the Command Line Tools and
[rustup](https://rustup.rs). Xcode is not needed.

```bash
git clone https://github.com/CrazyPit/mustr && cd mustr
macos/install.sh
```

This builds the app into `/Applications`, links the command to `~/.local/bin/mustr` and
installs the skill for the agents you have. The agents themselves are not part of mustr:
[Claude Code](https://claude.com/claude-code), [Codex](https://github.com/openai/codex),
[Cursor](https://cursor.com/cli).

More: [the command line](docs/cli.md) and [the app](docs/app.md).

A personal tool in daily use, at version 0.1. The app is not notarized, so macOS asks
for permission the first time it starts. [MIT](LICENSE)
