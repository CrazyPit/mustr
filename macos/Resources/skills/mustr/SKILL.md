---
name: mustr
description: >-
  Manage the user's mustr workspaces from the command line: list projects and
  workspaces, create a workspace for a task or ticket with git worktrees, start
  another coding agent (claude, codex, cursor) in it with a task, clean up finished
  workspaces. Use when the user mentions mustr or a workspace of theirs, asks to
  start a task in a separate workspace, to hand work to another agent, or to close
  workspaces that are no longer needed.
---

# mustr

mustr keeps work in projects → workspaces → agents, under `~/.mustr`. The mustr app
shows the same data and follows every change made here at once.

Inside a workspace folder the project and the workspace are known from the current
directory. Elsewhere name them: `-p <project>` and `-w <workspace>`.

## Look around

```bash
mustr                        # where you are: sources, agents, artifacts
mustr project ls
mustr w ls -p webapp         # workspaces of a project
mustr source ls -p webapp    # repositories its workspaces can use
mustr a ls -p webapp         # agents, and which of them run
mustr path tb-123 -p webapp  # a workspace's folder
```

The app may show a project or a workspace under another name: the lists say `shown as
"…"`. Commands take the name on the left.

A project marked `single workspace` in `mustr project ls` keeps all its work in the
workspace it has, and takes no other. Open another agent there instead. Do not lift
the limit (`mustr project single <project> --off`) unless the user asks.

## Start a task in its own workspace

```bash
mustr w add tb-123 -p webapp -d "Fix login redirect"
mustr w src add-worktree backend -p webapp -w tb-123   # own git worktree, branch tb-123
mustr w src add docs -p webapp -w tb-123               # or a plain link, shared
mustr a open --gui -p webapp -w tb-123 -m "Fix the login redirect. Ticket TB-123: …"
```

- Always pass `--gui`: it opens the agent in a tab of the mustr app and returns at
  once. Without it the agent would try to take over your own terminal and hang.
- The new agent knows nothing of this conversation. Put everything it needs in
  `-m`: the goal, the ticket text, what is decided already, how to check the result.
- Code goes in `src/<source>` of the workspace, notes and plans in its `docs/`.
- `-t claude|codex|cursor` picks the kind; by default it is the project's.
- For a second agent in the same workspace give it a name:
  `mustr a open review --gui -w tb-123 -m "Review the changes in src/backend"`.
- A running agent takes no new prompts this way; the command says it is running.

## Clean up

```bash
mustr w rm tb-123 -p webapp        # to mustr's trash; worktrees and branches stay
mustr w restore tb-123 -p webapp   # and back
```

- If an agent runs there, `rm` refuses. Do not add `--force`, which stops it, unless
  the user said to stop that agent.
- Ask before removing workspaces the user did not name, and before anything that
  cannot be undone: `--permanent`, `mustr w purge`, `mustr project rm` (deletes the
  project with all its workspaces).
- Do not remove the workspace you are running in.

`mustr <command> --help` has the rest.
