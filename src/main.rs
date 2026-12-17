use std::error::Error;
use std::io::{IsTerminal, Write};
use std::path::PathBuf;
use std::process::ExitCode;
use std::time::{Duration, Instant};

use clap::{Parser, Subcommand};
use owo_colors::{OwoColorize, Stream};
use time::OffsetDateTime;
use time::format_description::well_known::Rfc3339;

use mustr::activity::{self, Activity};
use mustr::agent::{self, AgentKind, process_alive};
use mustr::config::{Config, ProjectConfig};
use mustr::context::{self, Context};
use mustr::mount;
use mustr::project;
use mustr::render::humanize_age;
use mustr::setup;
use mustr::slug::slugify;
use mustr::source;
use mustr::status::{self, GlobalStatus, ProjectStatus, Status, WorkspaceStatus};
use mustr::store::Store;
use mustr::workspace::{self, Workspace};

#[derive(Parser)]
#[command(
    name = "mustr",
    version,
    about = "Command center for coding-agent work"
)]
struct Cli {
    #[command(subcommand)]
    command: Option<Command>,
}

#[derive(Subcommand)]
enum Command {
    /// Show an overview of the current context (also the default with no command)
    Status,
    /// Manage projects
    #[command(alias = "p")]
    Project {
        #[command(subcommand)]
        command: ProjectCommand,
    },
    /// Manage workspaces
    #[command(alias = "w")]
    Workspace {
        /// Project slug to act on (defaults to the selected project)
        #[arg(short = 'p', long, global = true)]
        project: Option<String>,
        #[command(subcommand)]
        command: WorkspaceCommand,
    },
    /// Print a workspace's path, for `cd "$(mustr path tb-123)"`
    Path {
        /// Workspace slug
        slug: String,
        /// Project slug (defaults to the selected project)
        #[arg(short = 'p', long)]
        project: Option<String>,
    },
    /// Manage a project's sources (external repos and dirs)
    #[command(alias = "src")]
    Source {
        /// Project slug to act on (defaults to the selected project)
        #[arg(short = 'p', long, global = true)]
        project: Option<String>,
        #[command(subcommand)]
        command: SourceCommand,
    },
    /// Get, set, or list global config (`~/.mustr/config.toml`)
    Config {
        /// Config key (omit to list all keys)
        key: Option<String>,
        /// New value (omit to read the current one)
        value: Option<String>,
        /// Clear the key, reverting it to its default
        #[arg(long, conflicts_with = "value")]
        unset: bool,
    },
    /// Put the installed app's `mustr` on PATH and teach coding agents to use it
    /// (the app does this each time it starts)
    Setup,
    /// Open coding agents in a workspace
    #[command(alias = "a")]
    Agent {
        /// Project slug; bare `-p` (no value) means the cwd project
        #[arg(short = 'p', long, num_args = 0..=1, global = true)]
        project: Option<Option<String>>,
        /// Workspace slug (defaults to the cwd workspace)
        #[arg(short = 'w', long, global = true)]
        workspace: Option<String>,
        #[command(subcommand)]
        command: AgentCommand,
    },
}

#[derive(Subcommand)]
enum AgentCommand {
    /// Open an agent (resumes its session, or starts a fresh one)
    #[command(alias = "o")]
    Open {
        /// Agent address `[ws/]slug` — pass to run more than one (default: main)
        address: Option<String>,
        /// An existing agent by its mustr id, which a rename does not change
        #[arg(long, hide = true, conflicts_with_all = ["address", "gui"])]
        id: Option<String>,
        /// Agent kind for a new agent (default: the project's, else claude)
        #[arg(
            short = 't',
            long = "type",
            visible_alias = "agent",
            visible_short_alias = 'a'
        )]
        kind: Option<String>,
        /// Initial prompt the session starts working on
        #[arg(short = 'm', long = "prompt")]
        prompt: Option<String>,
        /// Record what the agent is doing (working, waiting, done) for a GUI.
        /// Only claude reports it
        #[arg(long)]
        track: bool,
        /// Open it in the mustr app instead of this terminal, and return at once
        #[arg(long, conflicts_with = "track")]
        gui: bool,
    },
    /// Report an agent's activity (called by the hooks `open --track` installs)
    #[command(hide = true)]
    Mark {
        /// idle, working, waiting or done; resumed is working if it was waiting
        state: String,
    },
    /// List the project's agents (across all workspaces)
    #[command(alias = "ls")]
    List {
        /// Only show currently running agents
        #[arg(short = 'a', long)]
        active: bool,
    },
    /// Terminate a running agent
    #[command(alias = "stop")]
    Close {
        /// Agent address `[ws/]slug`
        address: String,
        /// Send SIGKILL instead of SIGTERM
        #[arg(short = 'f', long)]
        force: bool,
    },
    /// Remove an agent record (its session transcript is untouched)
    #[command(alias = "remove")]
    Rm {
        /// Agent address `[ws/]slug`
        address: String,
        /// Stop it if it runs, and skip the confirmation prompt
        #[arg(
            short = 'f',
            long = "force",
            visible_alias = "yes",
            visible_short_alias = 'y'
        )]
        force: bool,
    },
    /// Rename an agent
    #[command(alias = "mv")]
    Rename {
        /// Current address `[ws/]slug`
        address: String,
        /// New slug
        new_slug: String,
    },
}

#[derive(Subcommand)]
enum WsSourceCommand {
    /// Symlink a source into src/ (target: a source slug or a path)
    #[command(alias = "add-dir", visible_alias = "a")]
    Add {
        /// Source slug or path to materialize (omit with --all)
        target: Option<String>,
        /// Symlink every registered project source
        #[arg(short = 'a', long)]
        all: bool,
    },
    /// Cut a git worktree into src/ (target: a source slug or a git repo path)
    AddWorktree {
        /// Source slug or path; must be a git repo
        target: String,
        /// Worktree branch (default: the workspace slug)
        #[arg(long)]
        branch: Option<String>,
        /// Base branch to cut from (auto-detected if omitted)
        #[arg(long = "base-branch")]
        base_branch: Option<String>,
    },
    /// Convert an existing symlink mount into a worktree, in place
    CreateWorktree {
        /// Slug of the symlink mount in src/
        slug: String,
        /// Worktree branch (default: the workspace slug)
        #[arg(long)]
        branch: Option<String>,
    },
    /// List materialized sources
    #[command(alias = "ls")]
    List,
    /// Remove a materialized source from src/
    #[command(alias = "remove")]
    Rm {
        /// Source slug
        slug: String,
        /// Skip confirmation and force-remove a dirty worktree
        #[arg(
            short = 'f',
            long = "force",
            visible_alias = "yes",
            visible_short_alias = 'y'
        )]
        force: bool,
    },
}

#[derive(Subcommand)]
enum SourceCommand {
    /// Register a directory (a git repo or a plain dir)
    #[command(visible_alias = "a")]
    Add {
        /// Path to a directory
        path: String,
        /// Slug (defaults to the slugified folder name)
        slug: Option<String>,
    },
    /// Remove a source (entry only; the real repo/dir is untouched)
    #[command(alias = "remove")]
    Rm {
        /// Source slug
        slug: String,
    },
    /// Rename a source
    #[command(alias = "mv")]
    Rename {
        /// Current slug
        slug: String,
        /// New slug
        new_slug: String,
    },
    /// List sources
    #[command(alias = "ls")]
    List,
}

#[derive(Subcommand)]
enum WorkspaceCommand {
    /// Create a workspace
    #[command(alias = "new", visible_alias = "a")]
    Add {
        /// Slug (spaces and punctuation are normalized)
        slug: String,
        /// Optional description
        #[arg(short = 'd', long)]
        description: Option<String>,
    },
    /// Print a workspace's full path, for `cd "$(mustr w path slug)"`
    Path {
        /// Workspace slug
        slug: String,
    },
    /// Remove a workspace (soft-delete to trash; --permanent to delete)
    #[command(alias = "remove")]
    Rm {
        /// Workspace slug (default: the cwd workspace)
        slug: Option<String>,
        /// Delete permanently instead of moving to trash
        #[arg(long)]
        permanent: bool,
        /// Stop running agents, and skip the confirmation prompt
        #[arg(
            short = 'f',
            long = "force",
            visible_alias = "yes",
            visible_short_alias = 'y'
        )]
        force: bool,
    },
    /// Permanently delete what is in the trash
    Purge {
        /// Only this one, as `w ls --all` shows it
        slug: Option<String>,
        /// Skip the confirmation prompt
        #[arg(
            short = 'f',
            long = "force",
            visible_alias = "yes",
            visible_short_alias = 'y'
        )]
        force: bool,
    },
    /// Manage the sources materialized in this workspace's src/
    #[command(alias = "src")]
    Source {
        /// Workspace slug (defaults to the cwd workspace)
        #[arg(short = 'w', long, global = true)]
        workspace: Option<String>,
        #[command(subcommand)]
        command: WsSourceCommand,
    },
    /// Rename a workspace and/or set its description
    Rename {
        /// Workspace slug
        slug: String,
        /// New slug (optional)
        new_slug: Option<String>,
        /// New description (optional)
        #[arg(short = 'd', long)]
        description: Option<String>,
    },
    /// Bring a workspace back from the trash
    Restore {
        /// Slug in the trash, as `w ls --all` shows it
        slug: String,
    },
    /// List workspaces
    #[command(alias = "ls")]
    List {
        /// Include the trash
        #[arg(long, visible_alias = "trash")]
        all: bool,
    },
    /// Search workspaces by slug and description (case-insensitive)
    Grep {
        /// Query string
        query: String,
        /// Include the trash
        #[arg(long, visible_alias = "trash")]
        all: bool,
    },
}

#[derive(Subcommand)]
enum ProjectCommand {
    /// Create a new project
    #[command(alias = "new", visible_alias = "a")]
    Add {
        /// Project slug (spaces and punctuation are normalized)
        slug: String,
    },
    /// Remove a project by slug
    #[command(alias = "remove")]
    Rm {
        /// Slug of the project to remove
        slug: String,
        /// Skip the confirmation prompt
        #[arg(
            short = 'f',
            long = "force",
            visible_alias = "yes",
            visible_short_alias = 'y'
        )]
        force: bool,
    },
    /// Rename a project (renames its folder)
    #[command(alias = "mv")]
    Rename {
        /// Current slug
        slug: String,
        /// New slug (spaces and punctuation are normalized)
        new_slug: String,
    },
    /// Show or set the fallback project used when the cwd is outside any project
    Default {
        /// Project slug to set as default (omit to show the current one)
        slug: Option<String>,
        /// Clear the default project
        #[arg(long)]
        unset: bool,
    },
    /// Limit a project to the one workspace it has; the app then shows it as one
    Single {
        /// Project slug (defaults to the selected project)
        slug: Option<String>,
        /// Allow more workspaces again
        #[arg(long)]
        off: bool,
    },
    /// List projects
    #[command(alias = "ls")]
    List,
}

fn main() -> ExitCode {
    let cli = Cli::parse();
    match run(cli) {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("error: {e}");
            ExitCode::FAILURE
        }
    }
}

/// Resolves the data root: `MUSTR_ROOT` if set (used by tests), else `~/.mustr`.
fn resolve_root() -> PathBuf {
    if let Some(root) = std::env::var_os("MUSTR_ROOT") {
        return PathBuf::from(root);
    }
    let home = std::env::var_os("HOME").expect("HOME environment variable is not set");
    PathBuf::from(home).join(".mustr")
}

fn run(cli: Cli) -> Result<(), Box<dyn Error>> {
    // Hooks run this on every turn from whatever directory the agent is in: it
    // needs no store and no context, only the path it was given.
    if let Some(Command::Agent {
        command: AgentCommand::Mark { state },
        ..
    }) = &cli.command
    {
        return mark_activity(state);
    }
    if let Some(Command::Setup) = &cli.command {
        return run_setup();
    }
    let store = Store::new(resolve_root());
    store.ensure()?;
    let ctx = current_context(&store);
    let command = cli.command.unwrap_or(Command::Status);
    match command {
        Command::Status => print_status(&store, &ctx),
        Command::Setup => unreachable!("handled above"),
        Command::Project { command } => run_project(&store, &ctx, command),
        Command::Workspace { project, command } => run_workspace(&store, &ctx, project, command),
        Command::Path { slug, project } => {
            let project = resolve_project(&store, &ctx, project)?;
            let path = workspace::path(&store, &project, &workspace_slug(&slug)?)?;
            println!("{}", path.display());
            Ok(())
        }
        Command::Source { project, command } => run_source(&store, &ctx, project, command),
        Command::Config { key, value, unset } => run_config(&store, key, value, unset),
        Command::Agent {
            project,
            workspace,
            command,
        } => run_agent(&store, &ctx, project, workspace, command),
    }
}

fn run_config(
    store: &Store,
    key: Option<String>,
    value: Option<String>,
    unset: bool,
) -> Result<(), Box<dyn Error>> {
    let mut cfg = Config::load(store)?;
    match (key, value, unset) {
        // No key: list every key with its current value (or "unset").
        (None, _, _) => {
            println!();
            for key in Config::KEYS {
                let shown = cfg.get(key)?.unwrap_or_else(|| "unset".to_string());
                println!("  {key} = {shown}");
            }
            println!();
        }
        (Some(key), None, false) => match cfg.get(&key)? {
            Some(v) => println!("{v}"),
            None => println!("{key} is unset"),
        },
        (Some(key), None, true) => {
            cfg.unset(&key)?;
            cfg.save(store)?;
            println!("Unset {key}");
        }
        (Some(key), Some(value), _) => {
            cfg.set(&key, &value)?;
            cfg.save(store)?;
            println!("Set {key} = {value}");
        }
    }
    Ok(())
}

fn run_agent(
    store: &Store,
    ctx: &Context,
    project: Option<Option<String>>,
    workspace: Option<String>,
    command: AgentCommand,
) -> Result<(), Box<dyn Error>> {
    // Outer None = no `-p`; Some(None) = bare `-p`. Both fall back to the cwd project.
    let p_given = project.is_some();
    let project = resolve_project(store, ctx, project.flatten())?;
    match command {
        AgentCommand::List { active } => {
            // `-p` (even bare) forces project-wide; otherwise scope to the cwd/-w
            // workspace when there is one, else fall back to the whole project.
            let scope = match workspace {
                _ if p_given => None,
                Some(slug) => Some(workspace_slug(&slug)?),
                None => current_workspace(ctx, &project).map(str::to_string),
            };
            print_agents(store, &project, scope, active)?;
        }

        AgentCommand::Open {
            address,
            id,
            kind,
            prompt,
            track,
            gui,
        } => {
            if let Some(id) = id {
                let ws = resolve_workspace(ctx, &project, workspace)?;
                let agent = agent::find(store, &project, &ws, &id)?
                    .ok_or_else(|| format!("no agent with id {id}"))?;
                return open_agent(store, &project, &ws, &agent, prompt.as_deref(), track);
            }
            // Default address is the `main` agent in the cwd/-w workspace.
            let address = address.unwrap_or_else(|| "main".to_string());
            let (ws, slug) = resolve_agent(ctx, &project, workspace, &address)?;
            // Kind only matters when creating a new agent; an existing record
            // keeps its own kind. Default chain: --type → project → global → claude.
            let kind_name = match kind {
                Some(k) => k,
                None => ProjectConfig::load(store, &project)?
                    .default_agent
                    .or(Config::load(store)?.default_agent)
                    .unwrap_or_else(|| "claude".to_string()),
            };
            let kind = AgentKind::parse(&kind_name).ok_or_else(|| {
                format!("unknown agent type '{kind_name}' (claude, codex, cursor)")
            })?;
            if gui {
                return open_in_gui(store, &project, &ws, kind, &slug, prompt.as_deref());
            }
            let agent = agent::resolve(store, &project, &ws, kind, &slug)?;
            open_agent(store, &project, &ws, &agent, prompt.as_deref(), track)?;
        }
        AgentCommand::Mark { state } => mark_activity(&state)?,
        AgentCommand::Close { address, force } => {
            let (ws, slug) = resolve_agent(ctx, &project, workspace, &address)?;
            match agent::close(store, &project, &ws, &slug, process_alive, |pid| {
                kill_pid(pid, force)
            }) {
                Some(pid) => println!("Closed agent {slug} (pid {pid})"),
                None => println!("Agent {slug} is not running"),
            }
        }
        AgentCommand::Rm { address, force } => {
            let (ws, slug) = resolve_agent(ctx, &project, workspace, &address)?;
            let pid = agent::running(store, &project, &ws, &slug, process_alive);
            stop_or_refuse(pid.map(|pid| (slug.clone(), pid)), force)?;
            if !force && !confirm_removal(&format!("agent '{slug}' in {ws}"))? {
                println!("Aborted.");
                return Ok(());
            }
            agent::remove(store, &project, &ws, &slug)?;
            println!("Removed agent {slug}");
        }
        AgentCommand::Rename { address, new_slug } => {
            let (ws, slug) = resolve_agent(ctx, &project, workspace, &address)?;
            let a = agent::rename(store, &project, &ws, &slug, &new_slug)?;
            println!("Renamed agent {slug} → {}", a.slug);
        }
    }
    Ok(())
}

/// Asks the mustr app to open the agent, starting the app if need be.
fn open_in_gui(
    store: &Store,
    project: &str,
    ws: &str,
    kind: AgentKind,
    slug: &str,
    prompt: Option<&str>,
) -> Result<(), Box<dyn Error>> {
    if let Some(pid) = agent::running(store, project, ws, slug, process_alive) {
        return Err(format!("agent '{slug}' is already running (pid {pid})").into());
    }
    let agent = agent::request_start(store, project, ws, kind, slug, prompt)?;
    let what = format!("{} '{slug}' in {project}/{ws}", agent.kind.as_str());
    if wake_app() {
        println!("Opening {what} in the mustr app");
    } else {
        println!("{what} will open when the mustr app runs");
    }
    Ok(())
}

/// Whether the mustr app runs, after starting it in the background if it did not.
fn wake_app() -> bool {
    // The app would look at the default root, not at this one.
    if !cfg!(target_os = "macos") || std::env::var_os("MUSTR_ROOT").is_some() {
        return false;
    }
    let succeeds = |cmd: &mut std::process::Command| {
        cmd.stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .status()
            .is_ok_and(|s| s.success())
    };
    // -a: this may run inside the app, and pgrep leaves out its own ancestors.
    if succeeds(std::process::Command::new("pgrep").args(["-ax", "mustr-app"])) {
        return true;
    }
    let exe = std::env::current_exe().and_then(|p| p.canonicalize());
    let mut open = std::process::Command::new("open");
    open.arg("-g");
    match exe.as_deref().ok().and_then(setup::bundle_of) {
        Some(app) => open.arg(app),
        None => open.args(["-b", "dev.mustr.app"]),
    };
    succeeds(&mut open)
}

/// Stops `running` agents when `force`d; otherwise they are a reason to refuse.
fn stop_or_refuse(
    running: impl IntoIterator<Item = (String, u32)>,
    force: bool,
) -> Result<(), Box<dyn Error>> {
    for (slug, pid) in running {
        if !force {
            return Err(
                format!("agent '{slug}' is running (pid {pid}); pass --force to stop it").into(),
            );
        }
        if !agent::terminate(pid, Duration::from_secs(3)) {
            return Err(format!("agent '{slug}' (pid {pid}) does not stop").into());
        }
    }
    Ok(())
}

/// Links the command and the skill of the app this binary is in.
fn run_setup() -> Result<(), Box<dyn Error>> {
    let exe = std::env::current_exe()?.canonicalize()?;
    let app = setup::bundle_of(&exe).ok_or("setup works only from inside mustr.app")?;
    let home = PathBuf::from(std::env::var_os("HOME").ok_or("HOME is not set")?);
    let agents = [claude_home(), codex_home(), home.join(".cursor")];
    for (path, outcome) in setup::run(app, &home, &agents)? {
        let note = match outcome {
            setup::Outcome::Linked => "linked",
            setup::Outcome::Unchanged => "up to date",
            setup::Outcome::Taken => "left alone, it is not mustr's",
        };
        println!("{}: {note}", path.display());
    }
    Ok(())
}

/// Records the activity a hook reported. Does nothing outside a tracked agent.
fn mark_activity(state: &str) -> Result<(), Box<dyn Error>> {
    let path = std::env::var_os(activity::STATE_ENV).map(PathBuf::from);
    if state == "resumed" {
        return Ok(path.map_or(Ok(()), |p| activity::resume(&p))?);
    }
    let activity =
        Activity::parse(state).ok_or_else(|| format!("unknown agent activity '{state}'"))?;
    if let Some(path) = path {
        activity::mark(&path, activity)?;
    }
    Ok(())
}

/// Sends SIGTERM (or SIGKILL with `force`) to `pid`, output suppressed.
fn kill_pid(pid: u32, force: bool) {
    let mut cmd = std::process::Command::new("kill");
    if force {
        cmd.arg("-9");
    }
    let _ = cmd
        .arg(pid.to_string())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .status();
}

/// Launches an agent as a child, holding a pid lock while it runs, then
/// reconciles its session id. Refuses if a live process already holds it.
/// `prompt` is handed to the agent CLI as its initial prompt. `track` makes the
/// agent report its activity through hooks.
fn open_agent(
    store: &Store,
    project: &str,
    ws: &str,
    agent: &agent::Agent,
    prompt: Option<&str>,
    track: bool,
) -> Result<(), Box<dyn Error>> {
    let slug = &agent.slug;
    if let Some(pid) = agent::running(store, project, ws, slug, process_alive) {
        return Err(format!(
            "{} '{slug}' is already running (pid {pid})",
            agent.kind.as_str()
        )
        .into());
    }
    // It can be renamed at any moment, also while it starts.
    let find = || agent::find(store, project, ws, &agent.id).ok().flatten();
    let slug_now = || find().map_or_else(|| slug.clone(), |a| a.slug);
    let exe = find_program(agent.kind)?;
    let cwd = store.workspace_path(project, ws);
    let codex_session = |since: &str| {
        let others: Vec<String> = agent::list(store, project, ws)?
            .into_iter()
            .filter(|a| a.id != agent.id)
            .filter_map(|a| a.session_id)
            .collect();
        agent::codex_discover(&codex_home(), &cwd, since, &others)
    };

    // Decide resume vs fresh and the session id (minting it for kinds that can).
    let (resume, session_id): (bool, Option<String>) = match agent.kind {
        AgentKind::Claude => match &agent.session_id {
            Some(id) if agent::claude_transcript_exists(&claude_home(), &cwd, id) => {
                (true, Some(id.clone()))
            }
            Some(id) => (false, Some(id.clone())),
            None => (false, Some(uuid::Uuid::now_v7().to_string())),
        },
        AgentKind::Cursor => match &agent.session_id {
            Some(id) => (true, Some(id.clone())),
            None => (true, Some(cursor_create_chat(&exe, &cwd)?)),
        },
        AgentKind::Codex => match &agent.session_id {
            Some(id) => (true, Some(id.clone())),
            // Codex mints its own id; look for one this agent has started, so we
            // resume even if a previous run never reached the post-exit step.
            None => match codex_session(&agent.created_at)? {
                Some(id) => (true, Some(id)),
                None => (false, None),
            },
        },
    };

    if let Some(id) = &session_id
        && agent.session_id.as_deref() != Some(id.as_str())
    {
        agent::set_session_id(store, project, ws, &slug_now(), id)?;
    }

    let (program, mut args) = agent::command(agent.kind, resume, session_id.as_deref(), prompt);
    activity::clear(store, project, ws, &agent.id);
    if track && agent.kind == AgentKind::Claude {
        // Before the positional prompt, which must stay last.
        let mustr = std::env::current_exe()?;
        let theme = activity::claude_theme(&claude_home());
        args.splice(
            0..0,
            [
                "--settings".to_string(),
                activity::claude_settings(&mustr, theme),
            ],
        );
    }
    if track && agent.kind == AgentKind::Cursor {
        // Without them it works as well, only its state stays unknown.
        if let Err(e) = activity::install_cursor_hooks(&cwd, &std::env::current_exe()?) {
            eprintln!("warning: cannot follow what cursor does: {e}");
        }
    }
    eprintln!(
        "{} {} '{slug}'",
        if resume { "resuming" } else { "starting" },
        agent.kind.as_str()
    );
    let mut child = std::process::Command::new(&exe)
        .args(&args)
        .current_dir(&cwd)
        .env(
            activity::STATE_ENV,
            store.agent_state_path(project, ws, &agent.id),
        )
        .spawn()
        .map_err(|e| format!("failed to start {program}: {e}"))?;
    agent::write_lock(store, project, ws, &slug_now(), child.id())?;
    let status = child.wait();
    // It may have been renamed, or removed, while it ran.
    let now = find();
    let slug = now.as_ref().map_or(slug, |a| &a.slug);
    agent::clear_lock(store, project, ws, slug);
    activity::clear(store, project, ws, &agent.id);
    let status = status.map_err(|e| format!("{program} exited abnormally: {e}"))?;

    // Codex mints its own id; capture it for next time.
    if matches!(agent.kind, AgentKind::Codex)
        && session_id.is_none()
        && now.is_some()
        && let Some(id) = codex_session(&agent.created_at)?
    {
        agent::set_session_id(store, project, ws, slug, &id)?;
    }
    // A GUI closes the terminal on success, so a failure must not look like one.
    if track && !status.success() {
        return Err(format!("{program} failed ({status})").into());
    }
    Ok(())
}

/// Codex config dir: `CODEX_HOME` if set, else `~/.codex`.
fn codex_home() -> PathBuf {
    if let Some(dir) = std::env::var_os("CODEX_HOME") {
        return PathBuf::from(dir);
    }
    let home = std::env::var_os("HOME").expect("HOME environment variable is not set");
    PathBuf::from(home).join(".codex")
}

/// The agent's CLI, wherever it is installed.
fn find_program(kind: AgentKind) -> Result<PathBuf, String> {
    let home = std::env::var_os("HOME").unwrap_or_default();
    agent::find_program(
        kind,
        std::env::var_os("PATH").as_deref(),
        std::path::Path::new(&home),
        std::path::Path::new("/Applications"),
    )
}

/// Creates a fresh empty cursor chat and returns its id. `create-chat` may print
/// the id and then never exit, so the id is all this waits for.
fn cursor_create_chat(
    exe: &std::path::Path,
    cwd: &std::path::Path,
) -> Result<String, Box<dyn Error>> {
    use std::io::BufRead;
    let mut child = std::process::Command::new(exe)
        .arg("create-chat")
        .current_dir(cwd)
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .spawn()
        .map_err(|e| format!("failed to run cursor-agent: {e}"))?;
    let out = child.stdout.take().expect("stdout is piped");
    let (tx, rx) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        let lines = std::io::BufReader::new(out).lines().map_while(Result::ok);
        // Anything with spaces is a message.
        let id = lines
            .map(|l| l.trim().to_string())
            .find(|l| !l.is_empty() && !l.contains(char::is_whitespace));
        let _ = tx.send(id);
    });
    let id = rx.recv_timeout(Duration::from_secs(30));
    // Let it finish by itself if it does.
    let end = Instant::now() + Duration::from_millis(300);
    let mut status = child.try_wait()?;
    while status.is_none() && Instant::now() < end {
        std::thread::sleep(Duration::from_millis(20));
        status = child.try_wait()?;
    }
    if status.is_none() {
        let _ = child.kill();
        let _ = child.wait();
    }
    match (id, status) {
        (_, Some(status)) if !status.success() => {
            Err(format!("cursor-agent create-chat failed ({status})").into())
        }
        (Ok(Some(id)), _) => Ok(id),
        (Ok(None), _) => Err("cursor-agent create-chat returned no id".into()),
        (Err(_), _) => Err("cursor-agent create-chat does not answer".into()),
    }
}

/// Lists agents as `ws/slug` rows. `scope` limits to one workspace; `None` spans the whole project. `active` keeps only running ones.
fn print_agents(
    store: &Store,
    project: &str,
    scope: Option<String>,
    active: bool,
) -> Result<(), Box<dyn Error>> {
    let source = match &scope {
        Some(ws) => agent::list(store, project, ws)?
            .into_iter()
            .map(|a| (ws.clone(), a))
            .collect(),
        None => agent::list_in_project(store, project)?,
    };

    let mut rows = Vec::new();
    for (ws, a) in source {
        let pid = agent::running(store, project, &ws, &a.slug, process_alive);
        if active && pid.is_none() {
            continue;
        }
        let name = format!("{ws}/{}", a.slug);
        let status = match pid {
            Some(pid) => format!("running (pid {pid})"),
            None => "idle".to_string(),
        };
        let session = a.session_id.clone().unwrap_or_else(|| "—".to_string());
        rows.push((name, a.kind.as_str(), status, session));
    }

    println!();
    let where_ = match &scope {
        Some(ws) => format!("{project}/{ws}"),
        None => project.to_string(),
    };
    let scope = if active {
        format!("agents · {where_} · active")
    } else {
        format!("agents · {where_}")
    };
    println!(
        "  {}",
        scope.if_supports_color(Stream::Stdout, |t| t.dimmed())
    );
    println!();

    if rows.is_empty() {
        let hint = if active {
            "  no running agents"
        } else {
            "  no agents — open one with `mustr agent open`"
        };
        println!("{hint}");
        println!();
        return Ok(());
    }

    let name_width = rows
        .iter()
        .map(|(n, ..)| n.chars().count())
        .max()
        .unwrap_or(0);
    for (name, kind, status, session) in &rows {
        let name = format!("{name:<name_width$}");
        println!(
            "  {}  {}  {}  {}",
            name.if_supports_color(Stream::Stdout, |t| t.bold()),
            format_args!("{kind:<7}").if_supports_color(Stream::Stdout, |t| t.dimmed()),
            status.if_supports_color(Stream::Stdout, |t| t.dimmed()),
            session.if_supports_color(Stream::Stdout, |t| t.dimmed()),
        );
    }

    println!();
    let count = format!(
        "{} agent{}",
        rows.len(),
        if rows.len() == 1 { "" } else { "s" }
    );
    println!(
        "  {}",
        count.if_supports_color(Stream::Stdout, |t| t.dimmed())
    );
    Ok(())
}

/// Renders the context overview (`mustr` with no command, or `mustr status`).
fn print_status(store: &Store, ctx: &Context) -> Result<(), Box<dyn Error>> {
    let status = status::build(store, ctx, process_alive)?;
    println!();
    match status {
        Status::Global(g) => render_global(g),
        Status::Project(p) => render_project(p),
        Status::Workspace(w) => render_workspace(w),
    }
    println!();
    Ok(())
}

const STATUS_RULE: &str = "────────────────────────────────────────────";

fn dim(s: &str) -> String {
    s.if_supports_color(Stream::Stdout, |t| t.dimmed())
        .to_string()
}

fn bold(s: &str) -> String {
    s.if_supports_color(Stream::Stdout, |t| t.bold())
        .to_string()
}

/// `mustr · <crumbs>` wordmark followed by a rule. Empty crumbs → bare `mustr`.
fn status_header(crumbs: &str) {
    if crumbs.is_empty() {
        println!("  {}", bold("mustr"));
    } else {
        println!("  {} {} {}", bold("mustr"), dim("·"), crumbs);
    }
    println!("  {}", dim(STATUS_RULE));
}

/// Prints `label` once in a dimmed left rail, then each line; later lines get a
/// blank rail so values column-align. Empty `lines` prints a dimmed dash.
fn rail(label: &str, width: usize, lines: &[String]) {
    if lines.is_empty() {
        println!("  {}  {}", dim(&format!("{label:<width$}")), dim("—"));
        return;
    }
    for (i, line) in lines.iter().enumerate() {
        let lab = if i == 0 {
            format!("{label:<width$}")
        } else {
            format!("{:<width$}", "")
        };
        println!("  {}  {line}", dim(&lab));
    }
}

/// `●` (green) when running, `○` (dimmed) when idle.
fn status_dot(running: bool) -> String {
    if running {
        "●"
            .if_supports_color(Stream::Stdout, |t| t.green())
            .to_string()
    } else {
        "○"
            .if_supports_color(Stream::Stdout, |t| t.dimmed())
            .to_string()
    }
}

fn render_workspace(w: WorkspaceStatus) {
    status_header(&format!("{} / {}", w.project, w.slug));
    if let Some(desc) = &w.description {
        println!();
        println!("  {desc}");
    }
    println!();

    let sw = w.sources.iter().map(|s| s.slug.len()).max().unwrap_or(0);
    let sources: Vec<String> = w
        .sources
        .iter()
        .map(|s| {
            format!(
                "{}  {}  {}",
                bold(&format!("{:<sw$}", s.slug)),
                dim(&format!("{:<8}", s.kind)),
                dim(&s.detail)
            )
        })
        .collect();
    rail("sources", 9, &sources);

    let aw = w.agents.iter().map(|a| a.slug.len()).max().unwrap_or(0);
    let agents: Vec<String> = w
        .agents
        .iter()
        .map(|a| {
            let state = match a.running {
                Some(pid) => dim(&format!("running · pid {pid}")),
                None => dim("idle"),
            };
            format!(
                "{} {}  {}  {}",
                status_dot(a.running.is_some()),
                bold(&format!("{:<aw$}", a.slug)),
                dim(&format!("{:<8}", a.kind)),
                state
            )
        })
        .collect();
    rail("agents", 9, &agents);

    let artifacts: Vec<String> = w.artifacts.iter().map(|a| bold(a)).collect();
    rail("artifacts", 9, &artifacts);

    println!();
    println!("  {}", dim(&w.path.display().to_string()));
}

fn render_project(p: ProjectStatus) {
    status_header(&p.project);
    println!();

    let width = "workspaces".len();
    let sw = p.workspaces.iter().map(|w| w.slug.len()).max().unwrap_or(0);
    let lines: Vec<String> = p
        .workspaces
        .iter()
        .map(|w| {
            let slug = bold(&format!("{:<sw$}", w.slug));
            match &w.description {
                Some(d) => format!("{slug}  {}", dim(d)),
                None => slug,
            }
        })
        .collect();
    rail("workspaces", width, &lines);
    rail(
        "agents",
        width,
        &[format!(
            "{} running · {} total",
            p.agents_running, p.agents_total
        )],
    );
    rail("trash", width, &[p.trash.to_string()]);
}

fn render_global(g: GlobalStatus) {
    status_header("");
    println!();

    if g.projects.is_empty() {
        println!(
            "  {}",
            dim("no projects yet — create one with `mustr project add <name>`")
        );
        return;
    }

    let width = "projects".len();
    let sw = g.projects.iter().map(|p| p.slug.len()).max().unwrap_or(0);
    let lines: Vec<String> = g
        .projects
        .iter()
        .map(|p| {
            let running = if p.running > 0 {
                format!(" · {} running", p.running)
            } else {
                String::new()
            };
            format!(
                "{}  {}",
                bold(&format!("{:<sw$}", p.slug)),
                dim(&format!(
                    "{} ws · {} agents{running}",
                    p.workspaces, p.agents
                ))
            )
        })
        .collect();
    rail("projects", width, &lines);

    let tw: usize = g.projects.iter().map(|p| p.workspaces).sum();
    let ta: usize = g.projects.iter().map(|p| p.agents).sum();
    let tr: usize = g.projects.iter().map(|p| p.running).sum();
    rail(
        "totals",
        width,
        &[format!(
            "{} projects · {tw} workspaces · {ta} agents · {tr} running",
            g.projects.len()
        )],
    );
}

/// Claude's config dir: `CLAUDE_CONFIG_DIR` if set, else `~/.claude`.
fn claude_home() -> PathBuf {
    if let Some(dir) = std::env::var_os("CLAUDE_CONFIG_DIR") {
        return PathBuf::from(dir);
    }
    let home = std::env::var_os("HOME").expect("HOME environment variable is not set");
    PathBuf::from(home).join(".claude")
}

/// The context derived from the current working directory.
fn current_context(store: &Store) -> Context {
    std::env::current_dir()
        .map(|cwd| context::context_from(store, &cwd))
        .unwrap_or_default()
}

/// Resolves the project to act on: the `--project` flag, else the project the
/// cwd is in. Errors when neither is available or the project does not exist.
fn resolve_project(
    store: &Store,
    ctx: &Context,
    flag: Option<String>,
) -> Result<String, Box<dyn Error>> {
    // Precedence: explicit flag, then the cwd project, then the configured
    // default (used only when the cwd is outside every project).
    let slug = flag
        .or_else(|| ctx.project.clone())
        .or_else(|| Config::load(store).ok().and_then(|c| c.default_project))
        .ok_or("not inside a project — pass --project <slug> or set one with `mustr project default <slug>`")?;
    if store.project_manifest_path(&slug).is_file() {
        Ok(slug)
    } else {
        Err(format!("project '{slug}' not found").into())
    }
}

fn run_source(
    store: &Store,
    ctx: &Context,
    project: Option<String>,
    command: SourceCommand,
) -> Result<(), Box<dyn Error>> {
    let project = resolve_project(store, ctx, project)?;
    match command {
        SourceCommand::Add { path, slug } => {
            let s = source::add(store, &project, &path, slug.as_deref())?;
            eprintln!("Added source {}", s.slug);
            println!("{}", s.path.display());
        }
        SourceCommand::Rm { slug } => {
            source::remove(store, &project, &slug)?;
            println!("Removed source {slug}");
        }
        SourceCommand::Rename { slug, new_slug } => {
            let s = source::rename(store, &project, &slug, &new_slug)?;
            println!("Renamed source {slug} → {}", s.slug);
        }
        SourceCommand::List => print_sources(store, &project)?,
    }
    Ok(())
}

fn run_workspace(
    store: &Store,
    ctx: &Context,
    project: Option<String>,
    command: WorkspaceCommand,
) -> Result<(), Box<dyn Error>> {
    let project = resolve_project(store, ctx, project)?;
    match command {
        WorkspaceCommand::Add { slug, description } => {
            let ws = workspace::add(store, &project, &workspace_slug(&slug)?, description)?;
            eprintln!("Created workspace {} in {project}", ws.slug);
            println!("{}", store.workspace_path(&project, &ws.slug).display());
        }
        WorkspaceCommand::Path { slug } => {
            let path = workspace::path(store, &project, &workspace_slug(&slug)?)?;
            println!("{}", path.display());
        }
        WorkspaceCommand::Rm {
            slug,
            permanent,
            force,
        } => {
            let slug = match slug {
                Some(slug) => workspace_slug(&slug)?,
                // Bare `w rm` targets the workspace the cwd is inside.
                None => current_workspace(ctx, &project)
                    .ok_or("not inside a workspace — pass its slug")?
                    .to_string(),
            };
            if permanent && !force && !confirm_removal(&format!("workspace '{slug}' permanently"))?
            {
                println!("Aborted.");
                return Ok(());
            }
            // Without a workspace there is nothing to stop, and the removal says so.
            let running = agent::running_in(store, &project, &slug, process_alive);
            stop_or_refuse(running.unwrap_or_default(), force)?;
            if permanent {
                workspace::delete(store, &project, &slug)?;
                println!("Deleted workspace {slug}");
            } else {
                let name = workspace::trash(store, &project, &slug)?;
                println!("Moved {slug} to trash{}", renamed_note(&slug, &name));
            }
        }
        WorkspaceCommand::Restore { slug } => {
            let slug = workspace_slug(&slug)?;
            let name = workspace::restore(store, &project, &slug)?;
            println!("Restored {slug}{}", renamed_note(&slug, &name));
        }
        WorkspaceCommand::Purge { slug, force } => {
            let slug = slug.map(|s| workspace_slug(&s)).transpose()?;
            let what = match &slug {
                Some(slug) => format!("workspace '{slug}' in the trash permanently"),
                None => "all workspaces in trash".to_string(),
            };
            if !force && !confirm_removal(&what)? {
                println!("Aborted.");
                return Ok(());
            }
            let n = workspace::purge(store, &project, slug.as_deref())?;
            println!("Purged {n} workspace{}", if n == 1 { "" } else { "s" });
        }
        WorkspaceCommand::Rename {
            slug,
            new_slug,
            description,
        } => {
            if new_slug.is_none() && description.is_none() {
                return Err("nothing to change — pass a new slug and/or --description".into());
            }
            let ws = workspace::rename(
                store,
                &project,
                &workspace_slug(&slug)?,
                new_slug.as_deref(),
                description.as_deref(),
            )?;
            println!("Updated {}", ws.slug);
        }
        WorkspaceCommand::List { all } => {
            let mut workspaces = workspace::list(store, &project)?;
            if all {
                workspaces.extend(workspace::list_trash(store, &project)?);
            }
            print_workspaces(&project, &workspaces, current_workspace(ctx, &project));
        }
        WorkspaceCommand::Grep { query, all } => {
            let workspaces = workspace::grep(store, &project, &query, all)?;
            print_workspaces(
                &format!("{project} · grep: {query}"),
                &workspaces,
                current_workspace(ctx, &project),
            );
        }
        WorkspaceCommand::Source { workspace, command } => {
            run_ws_source(store, ctx, &project, workspace, command)?;
        }
    }
    Ok(())
}

/// The on-disk path of a materialized source in a workspace's `src/`.
fn mount_path(store: &Store, project: &str, ws: &str, slug: &str) -> PathBuf {
    store.workspace_src_dir(project, ws).join(slug)
}

fn run_ws_source(
    store: &Store,
    ctx: &Context,
    project: &str,
    workspace: Option<String>,
    command: WsSourceCommand,
) -> Result<(), Box<dyn Error>> {
    let ws = resolve_workspace(ctx, project, workspace)?;
    let project = project.to_string();
    match command {
        WsSourceCommand::Add { target, all } => {
            if all {
                let added = mount::add_all(store, &project, &ws)?;
                eprintln!(
                    "Linked {} source{}",
                    added.len(),
                    if added.len() == 1 { "" } else { "s" }
                );
                for m in &added {
                    println!("{}", mount_path(store, &project, &ws, &m.slug).display());
                }
            } else if let Some(target) = target {
                let m = mount::add(store, &project, &ws, &target, mount::Materialize::Link)?;
                eprintln!("Linked {}", m.slug);
                println!("{}", mount_path(store, &project, &ws, &m.slug).display());
            } else {
                return Err("pass a source slug/path or --all".into());
            }
        }
        WsSourceCommand::AddWorktree {
            target,
            branch,
            base_branch,
        } => {
            let mode = mount::Materialize::Worktree {
                branch,
                base: base_branch,
            };
            let m = mount::add(store, &project, &ws, &target, mode)?;
            if let mount::MountKind::Worktree { branch } = &m.kind {
                eprintln!("Added worktree {} on {branch}", m.slug);
            }
            println!("{}", mount_path(store, &project, &ws, &m.slug).display());
        }
        WsSourceCommand::CreateWorktree { slug, branch } => {
            let m = mount::convert_to_worktree(store, &project, &ws, &slug, branch.as_deref())?;
            if let mount::MountKind::Worktree { branch } = &m.kind {
                eprintln!("Converted {} to a worktree on {branch}", m.slug);
            }
            println!("{}", mount_path(store, &project, &ws, &m.slug).display());
        }
        WsSourceCommand::List => print_mounts(store, &project, &ws)?,
        WsSourceCommand::Rm { slug, force } => {
            if !force && !confirm_removal(&format!("source '{slug}' from {ws}"))? {
                println!("Aborted.");
                return Ok(());
            }
            mount::remove(store, &project, &ws, &slug, force)?;
            println!("Removed source {slug} from {ws}");
        }
    }
    Ok(())
}

/// The workspace a command names. They used to be in dirs, so a `/` gets an error
/// rather than a workspace with a name nobody meant.
fn workspace_slug(input: &str) -> Result<String, Box<dyn Error>> {
    if input.contains('/') {
        return Err(format!("'{input}' is not a workspace name: there is no '/' in them").into());
    }
    Ok(slugify(input))
}

/// Tells that a workspace could not keep its name on the way.
fn renamed_note(slug: &str, name: &str) -> String {
    if name == slug {
        String::new()
    } else {
        format!(" as {name} (name was taken)")
    }
}

/// Resolves the workspace to act on: `-w`, else the one the cwd is in.
fn resolve_workspace(
    ctx: &Context,
    project: &str,
    workspace: Option<String>,
) -> Result<String, Box<dyn Error>> {
    match workspace {
        Some(slug) => workspace_slug(&slug),
        None => Ok(current_workspace(ctx, project)
            .ok_or("not inside a workspace — pass --workspace <slug>")?
            .to_string()),
    }
}

/// Resolves an agent target from address `[ws/]slug`: a workspace in the address
/// wins (so a row from `a ls` pastes back), else `-w`/cwd. Returns
/// (workspace, agent-slug).
fn resolve_agent(
    ctx: &Context,
    project: &str,
    workspace: Option<String>,
    address: &str,
) -> Result<(String, String), Box<dyn Error>> {
    let (ws, slug) = agent::parse_target(address);
    let ws = match ws {
        Some(ws) => workspace_slug(ws)?,
        None => resolve_workspace(ctx, project, workspace)?,
    };
    Ok((ws, slug.to_string()))
}

fn print_mounts(store: &Store, project: &str, workspace: &str) -> Result<(), Box<dyn Error>> {
    let mounts = mount::list(store, project, workspace)?;

    println!();
    let header = format!("sources · {project}/{workspace}");
    println!(
        "  {}",
        header.if_supports_color(Stream::Stdout, |t| t.dimmed())
    );
    println!();

    if mounts.is_empty() {
        println!("  no sources — add one with `mustr w src add <slug>`");
        println!();
        return Ok(());
    }

    let slug_width = mounts
        .iter()
        .map(|m| m.slug.chars().count())
        .max()
        .unwrap_or(0);
    for m in &mounts {
        let (kind, detail) = match &m.kind {
            mount::MountKind::Worktree { branch } => ("worktree", branch.clone()),
            mount::MountKind::Link { target } => ("link", target.display().to_string()),
        };
        let slug = format!("{:<slug_width$}", m.slug);
        println!(
            "  {}  {}  {}",
            slug.if_supports_color(Stream::Stdout, |t| t.bold()),
            format_args!("{kind:<8}").if_supports_color(Stream::Stdout, |t| t.dimmed()),
            detail.if_supports_color(Stream::Stdout, |t| t.dimmed()),
        );
    }

    println!();
    let count = format!(
        "{} source{}",
        mounts.len(),
        if mounts.len() == 1 { "" } else { "s" }
    );
    println!(
        "  {}",
        count.if_supports_color(Stream::Stdout, |t| t.dimmed())
    );
    Ok(())
}

/// The workspace the cwd is in, if it is in `project`.
fn current_workspace<'a>(ctx: &'a Context, project: &str) -> Option<&'a str> {
    ctx.workspace
        .as_deref()
        .filter(|_| ctx.project.as_deref() == Some(project))
}

fn run_project(
    store: &Store,
    ctx: &Context,
    command: ProjectCommand,
) -> Result<(), Box<dyn Error>> {
    match command {
        ProjectCommand::Add { slug } => {
            let project = project::add(store, &slug)?;
            eprintln!("Created project {}", project.slug);
            println!("{}", store.project_dir(&project.slug).display());
        }
        ProjectCommand::Rm { slug, force } => {
            if !force && !confirm_removal(&format!("project '{slug}'"))? {
                println!("Aborted.");
                return Ok(());
            }
            project::remove(store, &slug)?;
            println!("Removed project {slug}");
        }
        ProjectCommand::Rename { slug, new_slug } => {
            let project = project::rename(store, &slug, &new_slug)?;
            println!("Renamed {slug} → {}", project.slug);
        }
        ProjectCommand::Default { slug, unset } => {
            let mut cfg = Config::load(store)?;
            if unset {
                cfg.default_project = None;
                cfg.save(store)?;
                println!("Cleared default project");
            } else if let Some(slug) = slug {
                let slug = slugify(&slug);
                if !store.project_manifest_path(&slug).is_file() {
                    return Err(format!("project '{slug}' not found").into());
                }
                cfg.default_project = Some(slug.clone());
                cfg.save(store)?;
                println!("Default project set to {slug}");
            } else {
                match cfg.default_project {
                    Some(p) => println!("{p}"),
                    None => println!("no default project set"),
                }
            }
        }
        ProjectCommand::Single { slug, off } => {
            let slug = resolve_project(store, ctx, slug)?;
            project::set_single_workspace(store, &slug, !off)?;
            if off {
                println!("Project {slug} can have many workspaces");
            } else {
                println!("Project {slug} is limited to a single workspace");
            }
        }
        ProjectCommand::List => print_list(store, ctx)?,
    }
    Ok(())
}

/// Confirms a destructive removal of `what`. Prompts only when stdin is a TTY;
/// otherwise refuses so non-interactive callers must pass `--yes` explicitly.
fn confirm_removal(what: &str) -> Result<bool, Box<dyn Error>> {
    if !std::io::stdin().is_terminal() {
        return Err("refusing to delete without --yes (no TTY to confirm)".into());
    }
    print!("Delete {what}? [y/N] ");
    std::io::stdout().flush()?;
    let mut answer = String::new();
    std::io::stdin().read_line(&mut answer)?;
    Ok(matches!(answer.trim(), "y" | "Y" | "yes"))
}

fn print_list(store: &Store, ctx: &Context) -> Result<(), Box<dyn Error>> {
    let projects = project::list(store)?;
    let current = ctx.project.as_deref();

    if projects.is_empty() {
        println!();
        println!("  No projects yet. Create one with `mustr project add <name>`.");
        println!();
        return Ok(());
    }

    let slug_width = projects
        .iter()
        .map(|p| p.slug.chars().count())
        .max()
        .unwrap_or(0);
    let now = OffsetDateTime::now_utc();

    println!();
    let header = format!("projects · {}", store.projects_dir().display());
    println!(
        "  {}",
        header.if_supports_color(Stream::Stdout, |t| t.dimmed())
    );
    println!();

    for project in &projects {
        let is_current = current == Some(project.slug.as_str());
        let marker = if is_current { "★" } else { " " };
        let slug = format!("{:<width$}", project.slug, width = slug_width);
        let mut age = age_label(&project.created_at, now);
        if let Some(title) = &project.title {
            age.push_str(&format!(" · shown as \"{title}\""));
        }
        if project.single_workspace {
            age.push_str(" · single workspace");
        }

        println!(
            "  {} {}  {}",
            marker.if_supports_color(Stream::Stdout, |t| t.yellow()),
            slug.if_supports_color(Stream::Stdout, |t| t.bold()),
            age.if_supports_color(Stream::Stdout, |t| t.dimmed()),
        );
    }

    println!();
    let count = format!(
        "{} project{}",
        projects.len(),
        if projects.len() == 1 { "" } else { "s" }
    );
    println!(
        "  {}",
        count.if_supports_color(Stream::Stdout, |t| t.dimmed())
    );
    Ok(())
}

fn print_workspaces(scope: &str, workspaces: &[Workspace], current: Option<&str>) {
    println!();
    let header = format!("workspaces · {scope}");
    println!(
        "  {}",
        header.if_supports_color(Stream::Stdout, |t| t.dimmed())
    );
    println!();

    if workspaces.is_empty() {
        println!("  no matching workspaces");
        println!();
        return;
    }

    let now = OffsetDateTime::now_utc();
    let name_width = workspaces
        .iter()
        .map(|w| w.slug.chars().count())
        .max()
        .unwrap_or(0);
    let desc_width = workspaces
        .iter()
        .map(|w| w.description.as_deref().unwrap_or("").chars().count())
        .max()
        .unwrap_or(0);

    for w in workspaces {
        let is_current = !w.trashed && current == Some(w.slug.as_str());
        let marker = if is_current { "★" } else { " " };
        let name = format!("{:<name_width$}", w.slug);
        let desc = format!("{:<desc_width$}", w.description.as_deref().unwrap_or(""));
        let mut age = age_label(&w.created_at, now);
        if let Some(title) = &w.title {
            age.push_str(&format!(" · shown as \"{title}\""));
        }
        if w.trashed {
            age.push_str(" · in trash");
        }
        println!(
            "  {} {}  {}  {}",
            marker.if_supports_color(Stream::Stdout, |t| t.yellow()),
            name.if_supports_color(Stream::Stdout, |t| t.bold()),
            desc,
            age.if_supports_color(Stream::Stdout, |t| t.dimmed()),
        );
    }

    println!();
    let count = format!(
        "{} workspace{}",
        workspaces.len(),
        if workspaces.len() == 1 { "" } else { "s" }
    );
    println!(
        "  {}",
        count.if_supports_color(Stream::Stdout, |t| t.dimmed())
    );
}

fn print_sources(store: &Store, project: &str) -> Result<(), Box<dyn Error>> {
    let sources = source::list(store, project)?;

    println!();
    let header = format!("sources · {project}");
    println!(
        "  {}",
        header.if_supports_color(Stream::Stdout, |t| t.dimmed())
    );
    println!();

    if sources.is_empty() {
        println!("  no sources — add one with `mustr source add <path>`");
        println!();
        return Ok(());
    }

    let slug_width = sources
        .iter()
        .map(|s| s.slug.chars().count())
        .max()
        .unwrap_or(0);

    for s in &sources {
        // A "(git)" tag marks repos that can be materialized as worktrees.
        let tag = if mount::is_git_worktree(&s.path) {
            "(git)"
        } else {
            "     "
        };
        let slug = format!("{:<slug_width$}", s.slug);
        println!(
            "  {}  {}  {}",
            slug.if_supports_color(Stream::Stdout, |t| t.bold()),
            tag.if_supports_color(Stream::Stdout, |t| t.dimmed()),
            s.path
                .display()
                .if_supports_color(Stream::Stdout, |t| t.dimmed()),
        );
    }

    println!();
    let count = format!(
        "{} source{}",
        sources.len(),
        if sources.len() == 1 { "" } else { "s" }
    );
    println!(
        "  {}",
        count.if_supports_color(Stream::Stdout, |t| t.dimmed())
    );
    Ok(())
}

/// Human age from an RFC3339 `created_at`, or empty if it cannot be parsed.
fn age_label(created_at: &str, now: OffsetDateTime) -> String {
    match OffsetDateTime::parse(created_at, &Rfc3339) {
        Ok(created) => humanize_age((now - created).whole_seconds()),
        Err(_) => String::new(),
    }
}
