//! Coding-agent sessions in a workspace. mustr owns a stable per-(workspace,
//! slug) record, builds the right launch command per agent kind, and guards
//! double-launch with its own pid lock (agent-agnostic) since most agents have
//! no live-instance registry.

use std::ffi::OsStr;
use std::io::BufRead;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};
use time::OffsetDateTime;
use time::format_description::well_known::Rfc3339;

use crate::error::{Error, Result};
use crate::slug::slugify;
use crate::store::{Store, atomic_write, now_rfc3339};

/// Kind of coding agent.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum AgentKind {
    Claude,
    Codex,
    Cursor,
}

impl AgentKind {
    /// Parses an agent kind name.
    pub fn parse(s: &str) -> Option<AgentKind> {
        match s {
            "claude" => Some(AgentKind::Claude),
            "codex" => Some(AgentKind::Codex),
            "cursor" => Some(AgentKind::Cursor),
            _ => None,
        }
    }

    /// Display name.
    pub fn as_str(self) -> &'static str {
        match self {
            AgentKind::Claude => "claude",
            AgentKind::Codex => "codex",
            AgentKind::Cursor => "cursor",
        }
    }
}

/// A persisted agent in a workspace's `agents/` dir.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Agent {
    /// Stable mustr id (uuid v7).
    pub id: String,
    /// Slug; the record filename, not stored in the file.
    #[serde(skip)]
    pub slug: String,
    pub kind: AgentKind,
    /// The agent's own session id once known (some kinds mint it on first run).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session_id: Option<String>,
    /// Place among the workspace's agents once the user arranged them. Agents
    /// without one come after, oldest first.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub order: Option<u32>,
    pub created_at: String,
}

/// Loads the agent record for `slug`, creating it (kind `kind`, no session yet)
/// if absent.
pub fn resolve(
    store: &Store,
    project: &str,
    dir: &str,
    workspace: &str,
    kind: AgentKind,
    slug: &str,
) -> Result<Agent> {
    ensure_workspace(store, project, dir, workspace)?;
    let path = store.agent_manifest_path(project, dir, workspace, slug);
    if path.is_file() {
        return read_record(&path, slug);
    }
    let agent = new_record(kind, slug);
    write_record(&path, &agent)?;
    Ok(agent)
}

fn new_record(kind: AgentKind, slug: &str) -> Agent {
    Agent {
        id: uuid::Uuid::now_v7().to_string(),
        slug: slug.to_string(),
        kind,
        session_id: None,
        order: None,
        created_at: now_rfc3339(),
    }
}

/// A request to open an agent in the GUI.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct StartRequest {
    /// What the session starts working on.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub prompt: Option<String>,
}

/// Like [`resolve`], and asks the GUI to open the agent. The GUI watches for
/// these, or finds them the next time it runs.
pub fn request_start(
    store: &Store,
    project: &str,
    dir: &str,
    workspace: &str,
    kind: AgentKind,
    slug: &str,
    prompt: Option<&str>,
) -> Result<Agent> {
    ensure_workspace(store, project, dir, workspace)?;
    let path = store.agent_manifest_path(project, dir, workspace, slug);
    let existing = path.is_file();
    let agent = if existing {
        read_record(&path, slug)?
    } else {
        new_record(kind, slug)
    };
    let request = store.agent_start_path(project, dir, workspace, &agent.id);
    let raw = toml::to_string_pretty(&StartRequest {
        prompt: prompt.map(str::to_string),
    })
    .map_err(|source| Error::TomlWrite {
        path: request.clone(),
        source,
    })?;
    // The request first: the GUI may open a new agent the moment it sees one, and
    // must not do that without the prompt.
    atomic_write(&request, &raw)?;
    if !existing {
        write_record(&path, &agent)?;
    }
    Ok(agent)
}

/// Whether the agent waits for the GUI to open it.
pub fn start_requested(store: &Store, project: &str, dir: &str, workspace: &str, id: &str) -> bool {
    store
        .agent_start_path(project, dir, workspace, id)
        .is_file()
}

/// Takes the request to open the agent, if there is one. Only one taker gets it.
pub fn take_start(
    store: &Store,
    project: &str,
    dir: &str,
    workspace: &str,
    id: &str,
) -> Result<Option<StartRequest>> {
    let path = store.agent_start_path(project, dir, workspace, id);
    let mine = path.with_extension(format!("start.{}.taken", std::process::id()));
    match std::fs::rename(&path, &mine) {
        Ok(()) => {}
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(Error::io(&path, e)),
    }
    let raw = std::fs::read_to_string(&mine).map_err(|e| Error::io(&mine, e));
    let _ = std::fs::remove_file(&mine);
    let request = toml::from_str(&raw?).map_err(|source| Error::TomlRead { path, source })?;
    Ok(Some(request))
}

/// Records the agent's session id (after minting or discovery).
pub fn set_session_id(
    store: &Store,
    project: &str,
    dir: &str,
    workspace: &str,
    slug: &str,
    session_id: &str,
) -> Result<()> {
    let path = store.agent_manifest_path(project, dir, workspace, slug);
    let mut agent = read_record(&path, slug)?;
    agent.session_id = Some(session_id.to_string());
    write_record(&path, &agent)
}

/// Lists a workspace's agents in the user's order; see [`reorder`].
pub fn list(store: &Store, project: &str, dir: &str, workspace: &str) -> Result<Vec<Agent>> {
    ensure_workspace(store, project, dir, workspace)?;
    let agents_dir = store.workspace_path(project, dir, workspace).join("agents");
    let entries = match std::fs::read_dir(&agents_dir) {
        Ok(entries) => entries,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(e) => return Err(Error::io(&agents_dir, e)),
    };
    let mut agents = Vec::new();
    for entry in entries {
        let path = entry.map_err(|e| Error::io(&agents_dir, e))?.path();
        if path.extension().and_then(|e| e.to_str()) != Some("toml") {
            continue;
        }
        if let Some(slug) = path.file_stem().and_then(|s| s.to_str()) {
            agents.push(read_record(&path, slug)?);
        }
    }
    // Ids are time-ordered, so new agents line up behind the older ones.
    agents.sort_by(|a, b| {
        let place = |x: &Agent| x.order.unwrap_or(u32::MAX);
        (place(a), &a.id).cmp(&(place(b), &b.id))
    });
    Ok(agents)
}

/// Finds an agent by its id, which survives renames.
pub fn find(
    store: &Store,
    project: &str,
    dir: &str,
    workspace: &str,
    id: &str,
) -> Result<Option<Agent>> {
    let agents = list(store, project, dir, workspace)?;
    Ok(agents.into_iter().find(|a| a.id == id))
}

/// Arranges a workspace's agents: `slugs` come first, in this order, and any
/// agent it leaves out keeps its place behind them.
pub fn reorder(
    store: &Store,
    project: &str,
    dir: &str,
    workspace: &str,
    slugs: &[String],
) -> Result<()> {
    let mut agents = list(store, project, dir, workspace)?;
    for slug in slugs {
        if !agents.iter().any(|a| &a.slug == slug) {
            return Err(Error::NotFound {
                kind: "agent",
                slug: slug.clone(),
            });
        }
    }
    let place = |a: &Agent| slugs.iter().position(|s| s == &a.slug);
    agents.sort_by_key(|a| place(a).unwrap_or(usize::MAX)); // stable
    for (i, mut a) in (0u32..).zip(agents) {
        if a.order != Some(i) {
            a.order = Some(i);
            let path = store.agent_manifest_path(project, dir, workspace, &a.slug);
            write_record(&path, &a)?;
        }
    }
    Ok(())
}

/// Removes an agent record. Its session transcript is untouched.
pub fn remove(store: &Store, project: &str, dir: &str, workspace: &str, slug: &str) -> Result<()> {
    ensure_workspace(store, project, dir, workspace)?;
    let path = store.agent_manifest_path(project, dir, workspace, slug);
    if !path.is_file() {
        return Err(Error::NotFound {
            kind: "agent",
            slug: slug.to_string(),
        });
    }
    let id = read_record(&path, slug).map(|a| a.id);
    std::fs::remove_file(&path).map_err(|e| Error::io(&path, e))?;
    let _ = std::fs::remove_file(store.agent_lock_path(project, dir, workspace, slug));
    if let Ok(id) = id {
        crate::activity::clear(store, project, dir, workspace, &id);
        let _ = std::fs::remove_file(store.agent_start_path(project, dir, workspace, &id));
    }
    Ok(())
}

/// The workspace's running agents, as `(slug, pid)`.
pub fn running_in(
    store: &Store,
    project: &str,
    dir: &str,
    workspace: &str,
    is_alive: impl Fn(u32) -> bool,
) -> Result<Vec<(String, u32)>> {
    let agents = list(store, project, dir, workspace)?;
    Ok(agents
        .into_iter()
        .filter_map(|a| {
            let pid = running(store, project, dir, workspace, &a.slug, &is_alive)?;
            Some((a.slug, pid))
        })
        .collect())
}

/// Every agent across a project's workspaces (trash excluded), as
/// `(dir, workspace, agent)`, ordered by workspace, then as in [`list`].
pub fn list_in_project(store: &Store, project: &str) -> Result<Vec<(String, String, Agent)>> {
    let mut out = Vec::new();
    for ws in crate::workspace::list(store, project, None, false)? {
        for a in list(store, project, &ws.dir, &ws.slug)? {
            out.push((ws.dir.clone(), ws.slug.clone(), a));
        }
    }
    Ok(out)
}

/// Splits an agent address `[[dir/]ws/]slug` into its workspace prefix (the
/// `[dir/]ws` part, if present) and the agent slug. Lets a list row like
/// `dir/ws/slug` be pasted straight back into `close`/`rm`/`rename`/`open`.
pub fn parse_target(addr: &str) -> (Option<&str>, &str) {
    match addr.rsplit_once('/') {
        Some((ws, slug)) => (Some(ws), slug),
        None => (None, addr),
    }
}

/// Terminates a running agent: if a live process holds it, `kill` is invoked and
/// the lock cleared. Returns the pid that was signalled, or None if not running.
pub fn close(
    store: &Store,
    project: &str,
    dir: &str,
    workspace: &str,
    slug: &str,
    is_alive: impl Fn(u32) -> bool,
    kill: impl Fn(u32),
) -> Option<u32> {
    let pid = running(store, project, dir, workspace, slug, is_alive)?;
    kill(pid);
    clear_lock(store, project, dir, workspace, slug);
    Some(pid)
}

/// Renames an agent record, preserving its id and session id. Works on a running
/// agent too: its lock moves along.
pub fn rename(
    store: &Store,
    project: &str,
    dir: &str,
    workspace: &str,
    slug: &str,
    new: &str,
) -> Result<Agent> {
    ensure_workspace(store, project, dir, workspace)?;
    let path = store.agent_manifest_path(project, dir, workspace, slug);
    if !path.is_file() {
        return Err(Error::NotFound {
            kind: "agent",
            slug: slug.to_string(),
        });
    }
    let new_slug = slugify(new);
    if new_slug.is_empty() {
        return Err(Error::InvalidName {
            name: new.to_string(),
        });
    }
    if new_slug == slug {
        return read_record(&path, slug);
    }
    let new_path = store.agent_manifest_path(project, dir, workspace, &new_slug);
    if new_path.is_file() {
        return Err(Error::AlreadyExists {
            kind: "agent",
            slug: new_slug,
        });
    }
    // The lock goes first, so the new name never looks free while the agent runs.
    // Whatever lock lies at the new name has no record, so it is a leftover.
    let lock = store.agent_lock_path(project, dir, workspace, slug);
    let new_lock = store.agent_lock_path(project, dir, workspace, &new_slug);
    match std::fs::rename(&lock, &new_lock) {
        Ok(()) => {}
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            let _ = std::fs::remove_file(&new_lock);
        }
        Err(e) => return Err(Error::io(&new_lock, e)),
    }
    if let Err(e) = std::fs::rename(&path, &new_path) {
        let _ = std::fs::rename(&new_lock, &lock);
        return Err(Error::io(&new_path, e));
    }
    read_record(&new_path, &new_slug)
}

/// Builds the `(program, args)` to launch an agent. `resume` chooses restore vs
/// fresh; `session_id` is required except for a fresh Codex session. `prompt`,
/// when given, is appended as the CLI's positional initial prompt, so the
/// session opens already working on it.
pub fn command(
    kind: AgentKind,
    resume: bool,
    session_id: Option<&str>,
    prompt: Option<&str>,
) -> (String, Vec<String>) {
    let id = || session_id.expect("session id required").to_string();
    let (program, mut args): (&str, Vec<String>) = match (kind, resume) {
        (AgentKind::Claude, true) => ("claude", vec!["--resume".into(), id()]),
        (AgentKind::Claude, false) => ("claude", vec!["--session-id".into(), id()]),
        (AgentKind::Cursor, _) => ("cursor-agent", vec!["--resume".into(), id()]),
        (AgentKind::Codex, true) => ("codex", vec!["resume".into(), id()]),
        (AgentKind::Codex, false) => ("codex", vec![]),
    };
    if let Some(p) = prompt {
        args.push(p.to_string());
    }
    (program.to_string(), args)
}

/// Where an agent's CLI is: on `path` (the value of `PATH`), else where its
/// installer puts it. The Codex app links its CLI into `/usr/local/bin`, and a
/// later version moved the file, so that link may point nowhere. `apps` is
/// `/Applications`. The error says how to install it.
pub fn find_program(
    kind: AgentKind,
    path: Option<&OsStr>,
    home: &Path,
    apps: &Path,
) -> std::result::Result<PathBuf, String> {
    let name = match kind {
        AgentKind::Claude => "claude",
        AgentKind::Codex => "codex",
        AgentKind::Cursor => "cursor-agent",
    };
    let mut places: Vec<PathBuf> = path
        .map(|p| std::env::split_paths(p).map(|d| d.join(name)).collect())
        .unwrap_or_default();
    places.push(home.join(".local/bin").join(name));
    if kind == AgentKind::Codex {
        let resources = apps.join("Codex.app/Contents/Resources");
        places.push(resources.join("codex-cli/bin/codex"));
        places.push(resources.join("codex"));
    }
    if kind == AgentKind::Cursor {
        // The copy the Cursor app downloads for itself.
        places.push(home.join(
            "Library/Application Support/Cursor/User/globalStorage/\
             anysphere.cursor-agent-worker/agent-cli/.local/bin/cursor-agent",
        ));
    }
    // The agent starts in another directory, where a relative path means nothing.
    if let Some(found) = places.into_iter().find(|p| p.is_absolute() && runs(p)) {
        return Ok(found);
    }
    Err(match kind {
        AgentKind::Claude => {
            "claude is not installed. Install it with:\n  curl -fsSL https://claude.ai/install.sh | bash"
        }
        AgentKind::Codex => {
            "codex is not installed. Install the Codex app, or run:\n  npm install -g @openai/codex"
        }
        AgentKind::Cursor => {
            "cursor-agent is not installed. Install it with:\n  curl https://cursor.com/install -fsS | bash"
        }
    }
    .to_string())
}

/// Whether `path` leads to a file that can be executed.
fn runs(path: &Path) -> bool {
    let Ok(meta) = std::fs::metadata(path) else {
        return false;
    };
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        meta.is_file() && meta.permissions().mode() & 0o111 != 0
    }
    #[cfg(not(unix))]
    meta.is_file()
}

/// Stops `pid` and waits until it is gone: asks first, and after `patience`
/// insists. Returns whether it is gone.
pub fn terminate(pid: u32, patience: Duration) -> bool {
    for (signal, wait) in [
        (libc::SIGTERM, patience),
        (libc::SIGKILL, Duration::from_secs(1)),
    ] {
        if !process_alive(pid) {
            return true;
        }
        // SAFETY: plain signal to a pid that `process_alive` found positive.
        unsafe { libc::kill(pid as libc::pid_t, signal) };
        let end = Instant::now() + wait;
        while process_alive(pid) && Instant::now() < end {
            std::thread::sleep(Duration::from_millis(20));
        }
    }
    !process_alive(pid)
}

/// Writes the run lock with the live child `pid`.
pub fn write_lock(
    store: &Store,
    project: &str,
    dir: &str,
    workspace: &str,
    slug: &str,
    pid: u32,
) -> Result<()> {
    atomic_write(
        &store.agent_lock_path(project, dir, workspace, slug),
        &pid.to_string(),
    )
}

/// Clears the run lock (idempotent).
pub fn clear_lock(store: &Store, project: &str, dir: &str, workspace: &str, slug: &str) {
    let _ = std::fs::remove_file(store.agent_lock_path(project, dir, workspace, slug));
}

/// The live pid holding the agent, if any. A lock whose pid is dead (or
/// unparseable) is stale: it is removed and reported as not running.
pub fn running(
    store: &Store,
    project: &str,
    dir: &str,
    workspace: &str,
    slug: &str,
    is_alive: impl Fn(u32) -> bool,
) -> Option<u32> {
    let path = store.agent_lock_path(project, dir, workspace, slug);
    let Ok(raw) = std::fs::read_to_string(&path) else {
        return None;
    };
    if let Some(pid) = raw.trim().parse::<u32>().ok().filter(|p| is_alive(*p)) {
        Some(pid)
    } else {
        let _ = std::fs::remove_file(&path);
        None
    }
}

/// Whether `pid` is a live process this user can signal.
pub fn process_alive(pid: u32) -> bool {
    let Ok(pid) = libc::pid_t::try_from(pid) else {
        return false;
    };
    // SAFETY: signal 0 only performs the existence and permission checks.
    // `pid > 0` keeps it from addressing a process group.
    pid > 0 && unsafe { libc::kill(pid, 0) } == 0
}

/// Whether Claude has a transcript for `session_id` at `cwd`.
pub fn claude_transcript_exists(claude_home: &Path, cwd: &Path, session_id: &str) -> bool {
    claude_home
        .join("projects")
        .join(claude_path_slug(cwd))
        .join(format!("{session_id}.jsonl"))
        .is_file()
}

/// Claude Code's per-cwd project folder name: every non-alphanumeric character
/// becomes `-`.
pub fn claude_path_slug(path: &Path) -> String {
    path.to_string_lossy()
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() { c } else { '-' })
        .collect()
}

/// Finds the Codex session an agent started in `cwd`: the first one begun at or
/// after `since` (RFC3339) that is not in `taken`, the sessions of other agents
/// there. Codex mints its own ids, so this is the only way to learn them.
pub fn codex_discover(
    codex_home: &Path,
    cwd: &Path,
    since: &str,
    taken: &[String],
) -> Result<Option<String>> {
    let since = parse_time(since).unwrap_or(OffsetDateTime::UNIX_EPOCH);
    let mut rollouts: Vec<(OffsetDateTime, PathBuf)> = Vec::new();
    collect_jsonl(&codex_home.join("sessions"), &mut rollouts)?;

    let mut first: Option<(OffsetDateTime, String)> = None;
    for (modified, path) in rollouts {
        // Cheap, and skips nearly all of a long history without opening it.
        if modified < since {
            continue;
        }
        let Ok(file) = std::fs::File::open(&path) else {
            continue;
        };
        let mut line = String::new();
        if std::io::BufReader::new(file).read_line(&mut line).is_err() {
            continue;
        }
        let Ok(CodexMeta { payload }) = serde_json::from_str::<CodexMeta>(&line) else {
            continue;
        };
        let Some(id) = payload.id else { continue };
        if payload.cwd.as_deref() != cwd.to_str() || taken.contains(&id) {
            continue;
        }
        let started = payload
            .timestamp
            .as_deref()
            .and_then(parse_time)
            .unwrap_or(modified);
        if started >= since && first.as_ref().is_none_or(|(t, _)| started < *t) {
            first = Some((started, id));
        }
    }
    Ok(first.map(|(_, id)| id))
}

fn parse_time(s: &str) -> Option<OffsetDateTime> {
    OffsetDateTime::parse(s, &Rfc3339).ok()
}

#[derive(Deserialize)]
struct CodexMeta {
    #[serde(default)]
    payload: CodexPayload,
}

#[derive(Default, Deserialize)]
struct CodexPayload {
    id: Option<String>,
    cwd: Option<String>,
    timestamp: Option<String>,
}

fn collect_jsonl(dir: &Path, out: &mut Vec<(OffsetDateTime, PathBuf)>) -> Result<()> {
    let entries = match std::fs::read_dir(dir) {
        Ok(entries) => entries,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(()),
        Err(e) => return Err(Error::io(dir, e)),
    };
    for entry in entries {
        let entry = entry.map_err(|e| Error::io(dir, e))?;
        let path = entry.path();
        let meta = entry.metadata().map_err(|e| Error::io(&path, e))?;
        if meta.is_dir() {
            collect_jsonl(&path, out)?;
        } else if path.extension().and_then(|e| e.to_str()) == Some("jsonl") {
            let modified = meta.modified().unwrap_or(std::time::UNIX_EPOCH);
            out.push((modified.into(), path));
        }
    }
    Ok(())
}

fn ensure_workspace(store: &Store, project: &str, dir: &str, workspace: &str) -> Result<()> {
    if store
        .workspace_manifest_path(project, dir, workspace)
        .is_file()
    {
        Ok(())
    } else {
        Err(Error::NotFound {
            kind: "workspace",
            slug: workspace.to_string(),
        })
    }
}

fn read_record(path: &Path, slug: &str) -> Result<Agent> {
    let raw = std::fs::read_to_string(path).map_err(|e| Error::io(path, e))?;
    let mut agent: Agent = toml::from_str(&raw).map_err(|source| Error::TomlRead {
        path: path.to_path_buf(),
        source,
    })?;
    agent.slug = slug.to_string();
    Ok(agent)
}

fn write_record(path: &Path, agent: &Agent) -> Result<()> {
    let raw = toml::to_string_pretty(agent).map_err(|source| Error::TomlWrite {
        path: path.to_path_buf(),
        source,
    })?;
    atomic_write(path, &raw)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn setup() -> (tempfile::TempDir, Store) {
        let tmp = tempfile::tempdir().unwrap();
        let store = Store::new(tmp.path());
        store.ensure().unwrap();
        crate::project::add(&store, "proj").unwrap();
        crate::workspace::add(&store, "proj", "main", "ws", None).unwrap();
        (tmp, store)
    }

    #[test]
    fn parse_and_as_str() {
        assert_eq!(AgentKind::parse("claude"), Some(AgentKind::Claude));
        assert_eq!(AgentKind::parse("codex"), Some(AgentKind::Codex));
        assert_eq!(AgentKind::parse("cursor"), Some(AgentKind::Cursor));
        assert_eq!(AgentKind::parse("opencode"), None);
        assert_eq!(AgentKind::Codex.as_str(), "codex");
    }

    #[test]
    fn command_per_kind() {
        assert_eq!(
            command(AgentKind::Claude, false, Some("s"), None),
            ("claude".into(), vec!["--session-id".into(), "s".into()])
        );
        assert_eq!(
            command(AgentKind::Claude, true, Some("s"), None),
            ("claude".into(), vec!["--resume".into(), "s".into()])
        );
        assert_eq!(
            command(AgentKind::Cursor, false, Some("c"), None),
            ("cursor-agent".into(), vec!["--resume".into(), "c".into()])
        );
        assert_eq!(
            command(AgentKind::Codex, false, None, None),
            ("codex".into(), Vec::<String>::new())
        );
        assert_eq!(
            command(AgentKind::Codex, true, Some("x"), None),
            ("codex".into(), vec!["resume".into(), "x".into()])
        );
    }

    #[cfg(unix)]
    fn executable(path: &Path) {
        use std::os::unix::fs::PermissionsExt;
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(path, "").unwrap();
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755)).unwrap();
    }

    #[test]
    fn a_start_request_is_taken_once_and_survives_a_rename() {
        let (_tmp, store) = setup();
        let ask = |slug: &str, prompt| {
            request_start(&store, "proj", "main", "ws", AgentKind::Codex, slug, prompt).unwrap()
        };
        let take = |id: &str| take_start(&store, "proj", "main", "ws", id).unwrap();
        let asked = |id: &str| start_requested(&store, "proj", "main", "ws", id);

        let a = ask("main", Some("fix \"it\"\nnow"));
        assert_eq!(
            list(&store, "proj", "main", "ws").unwrap(),
            std::slice::from_ref(&a)
        );
        assert!(asked(&a.id));
        rename(&store, "proj", "main", "ws", "main", "review").unwrap();
        let prompt = take(&a.id).unwrap().prompt;
        assert_eq!(prompt.as_deref(), Some("fix \"it\"\nnow"));
        assert!(!asked(&a.id));
        assert_eq!(take(&a.id), None);

        // An existing agent keeps its record; the last request counts.
        ask("review", Some("one"));
        assert_eq!(ask("review", None).id, a.id);
        assert_eq!(take(&a.id), Some(StartRequest { prompt: None }));

        ask("review", None);
        remove(&store, "proj", "main", "ws", "review").unwrap();
        assert!(!asked(&a.id), "nothing is left to start");
    }

    #[test]
    fn running_in_lists_only_live_agents() {
        let (_tmp, store) = setup();
        for slug in ["a", "b", "c"] {
            resolve(&store, "proj", "main", "ws", AgentKind::Claude, slug).unwrap();
        }
        write_lock(&store, "proj", "main", "ws", "a", 1).unwrap();
        write_lock(&store, "proj", "main", "ws", "c", 3).unwrap();
        let live = running_in(&store, "proj", "main", "ws", |pid| pid == 3).unwrap();
        assert_eq!(live, [("c".to_string(), 3)]);
    }

    #[test]
    #[cfg(unix)]
    fn finds_programs_on_path_then_where_installers_put_them() {
        let tmp = tempfile::tempdir().unwrap();
        let t = tmp.path();
        let (home, apps, bin) = (t.join("home"), t.join("apps"), t.join("bin"));
        let path = std::env::join_paths(["rel".into(), bin.clone()]).unwrap();
        let find = |kind| find_program(kind, Some(&path), &home, &apps);

        // A link to nowhere and a file that cannot run do not count.
        std::fs::create_dir_all(&bin).unwrap();
        std::os::unix::fs::symlink(t.join("gone"), bin.join("codex")).unwrap();
        std::fs::write(bin.join("claude"), "").unwrap();
        assert!(find(AgentKind::Codex).unwrap_err().contains("npm install"));
        assert!(find(AgentKind::Claude).unwrap_err().contains("claude.ai"));
        assert!(find(AgentKind::Cursor).unwrap_err().contains("cursor.com"));

        let old = apps.join("Codex.app/Contents/Resources/codex");
        executable(&old);
        assert_eq!(find(AgentKind::Codex), Ok(old));
        let new = apps.join("Codex.app/Contents/Resources/codex-cli/bin/codex");
        executable(&new);
        assert_eq!(find(AgentKind::Codex), Ok(new));

        let own = home
            .join("Library/Application Support/Cursor/User/globalStorage")
            .join("anysphere.cursor-agent-worker/agent-cli/.local/bin/cursor-agent");
        executable(&own);
        assert_eq!(find(AgentKind::Cursor), Ok(own));
        let local = home.join(".local/bin/cursor-agent");
        executable(&local);
        assert_eq!(find(AgentKind::Cursor), Ok(local.clone()));
        assert_eq!(
            find_program(AgentKind::Cursor, None, &home, &apps),
            Ok(local)
        );
        let first = bin.join("cursor-agent");
        executable(&first);
        assert_eq!(find(AgentKind::Cursor), Ok(first), "PATH wins");
    }

    #[test]
    #[cfg(unix)]
    fn terminate_asks_then_insists() {
        use std::io::Read;
        for script in [
            "echo; exec sleep 60",
            "trap '' TERM; echo; while :; do sleep 1; done",
        ] {
            let mut child = std::process::Command::new("sh")
                .args(["-c", script])
                .stdout(std::process::Stdio::piped())
                .spawn()
                .unwrap();
            // It prints once its trap is set.
            let mut out = child.stdout.take().unwrap();
            out.read_exact(&mut [0]).unwrap();
            let pid = child.id();
            // A dead child counts as alive until its parent collects it.
            let reaper = std::thread::spawn(move || child.wait());
            assert!(terminate(pid, Duration::from_millis(300)));
            reaper.join().unwrap().unwrap();
            assert!(terminate(pid, Duration::ZERO), "already gone");
        }
    }

    #[test]
    fn command_appends_prompt() {
        assert_eq!(
            command(AgentKind::Claude, false, Some("s"), Some("/pr-review url")),
            (
                "claude".into(),
                vec!["--session-id".into(), "s".into(), "/pr-review url".into()]
            )
        );
        assert_eq!(
            command(AgentKind::Claude, true, Some("s"), Some("hi")),
            (
                "claude".into(),
                vec!["--resume".into(), "s".into(), "hi".into()]
            )
        );
        assert_eq!(
            command(AgentKind::Codex, false, None, Some("hi")),
            ("codex".into(), vec!["hi".into()])
        );
        assert_eq!(
            command(AgentKind::Cursor, true, Some("c"), Some("hi")),
            (
                "cursor-agent".into(),
                vec!["--resume".into(), "c".into(), "hi".into()]
            )
        );
    }

    #[test]
    fn resolve_creates_record_without_session_id() {
        let (_tmp, store) = setup();
        let a = resolve(&store, "proj", "main", "ws", AgentKind::Codex, "main").unwrap();
        assert_eq!(a.kind, AgentKind::Codex);
        assert_eq!(a.session_id, None);

        set_session_id(&store, "proj", "main", "ws", "main", "sid").unwrap();
        let b = resolve(&store, "proj", "main", "ws", AgentKind::Codex, "main").unwrap();
        assert_eq!(b.session_id.as_deref(), Some("sid"));
    }

    #[test]
    fn process_alive_tells_live_from_dead() {
        assert!(process_alive(std::process::id()));
        assert!(!process_alive(0));
        assert!(!process_alive(u32::MAX));
        let mut child = std::process::Command::new("true").spawn().unwrap();
        child.wait().unwrap();
        assert!(!process_alive(child.id()));
    }

    #[test]
    fn running_reflects_lock_and_liveness() {
        let (_tmp, store) = setup();
        assert_eq!(
            running(&store, "proj", "main", "ws", "main", |_| true),
            None
        );

        write_lock(&store, "proj", "main", "ws", "main", 4242).unwrap();
        assert_eq!(
            running(&store, "proj", "main", "ws", "main", |p| p == 4242),
            Some(4242)
        );
        // Dead pid -> stale -> removed -> not running.
        assert_eq!(
            running(&store, "proj", "main", "ws", "main", |_| false),
            None
        );
        assert!(
            !store
                .agent_lock_path("proj", "main", "ws", "main")
                .is_file()
        );

        clear_lock(&store, "proj", "main", "ws", "main");
        assert_eq!(
            running(&store, "proj", "main", "ws", "main", |_| true),
            None
        );
    }

    #[test]
    fn claude_transcript_exists_checks_cwd_slug_path() {
        let tmp = tempfile::tempdir().unwrap();
        let cwd = Path::new("/ws");
        let proj = tmp.path().join("projects").join(claude_path_slug(cwd));
        std::fs::create_dir_all(&proj).unwrap();
        assert!(!claude_transcript_exists(tmp.path(), cwd, "sid"));
        std::fs::write(proj.join("sid.jsonl"), "{}").unwrap();
        assert!(claude_transcript_exists(tmp.path(), cwd, "sid"));
    }

    #[test]
    fn codex_discover_finds_the_agents_own_session() {
        let tmp = tempfile::tempdir().unwrap();
        let day = tmp.path().join("sessions/2026/06/03");
        std::fs::create_dir_all(&day).unwrap();
        for (id, cwd, hour) in [
            ("elsewhere", "/else", 12),
            ("earlier", "/ws", 9),
            ("second", "/ws", 13),
            ("first", "/ws", 11),
        ] {
            std::fs::write(
                day.join(format!("rollout-{id}.jsonl")),
                format!(
                    r#"{{"type":"session_meta","payload":{{"id":"{id}","cwd":"{cwd}","timestamp":"2026-06-03T{hour:02}:00:00.5Z"}}}}"#
                ) + "\n{}\n",
            )
            .unwrap();
        }
        let find = |cwd: &str, since: &str, taken: &[&str]| {
            let taken: Vec<String> = taken.iter().map(|s| s.to_string()).collect();
            codex_discover(tmp.path(), Path::new(cwd), since, &taken).unwrap()
        };
        let ten = "2026-06-03T10:00:00Z";
        assert_eq!(find("/ws", ten, &[]).as_deref(), Some("first"));
        assert_eq!(find("/ws", ten, &["first"]).as_deref(), Some("second"));
        assert_eq!(find("/ws", ten, &["first", "second"]), None);
        assert_eq!(find("/nope", ten, &[]), None);
        // Nothing in the history is newer than a brand-new agent.
        assert_eq!(find("/ws", &now_rfc3339(), &[]), None);
    }

    #[test]
    fn codex_discover_accepts_a_session_without_a_timestamp() {
        let tmp = tempfile::tempdir().unwrap();
        let sessions = tmp.path().join("sessions");
        std::fs::create_dir_all(&sessions).unwrap();
        std::fs::write(
            sessions.join("rollout-a.jsonl"),
            r#"{"type":"session_meta","payload":{"id":"mine","cwd":"/ws"}}"#,
        )
        .unwrap();
        let found =
            codex_discover(tmp.path(), Path::new("/ws"), "2026-01-01T00:00:00Z", &[]).unwrap();
        assert_eq!(found.as_deref(), Some("mine"));
    }

    fn slugs(store: &Store) -> Vec<String> {
        let agents = list(store, "proj", "main", "ws").unwrap();
        agents.into_iter().map(|a| a.slug).collect()
    }

    #[test]
    fn agents_keep_the_order_they_were_given() {
        let (_tmp, store) = setup();
        let add = |slug| resolve(&store, "proj", "main", "ws", AgentKind::Claude, slug).unwrap();
        let arrange = |order: &[&str]| {
            let order: Vec<String> = order.iter().map(|s| s.to_string()).collect();
            reorder(&store, "proj", "main", "ws", &order)
        };
        for slug in ["main", "b", "a"] {
            add(slug);
        }
        assert_eq!(slugs(&store), ["main", "b", "a"], "oldest first");

        arrange(&["a", "main", "b"]).unwrap();
        assert_eq!(slugs(&store), ["a", "main", "b"]);
        add("0-new");
        assert_eq!(slugs(&store), ["a", "main", "b", "0-new"]);
        rename(&store, "proj", "main", "ws", "main", "z").unwrap();
        assert_eq!(slugs(&store), ["a", "z", "b", "0-new"]);

        // Agents it does not mention stay behind, in their old order.
        arrange(&["b"]).unwrap();
        assert_eq!(slugs(&store), ["b", "a", "z", "0-new"]);
        assert!(arrange(&["a", "ghost"]).is_err());
        assert_eq!(slugs(&store), ["b", "a", "z", "0-new"]);
    }

    #[test]
    fn renaming_a_running_agent_keeps_it_running() {
        let (_tmp, store) = setup();
        let a = resolve(&store, "proj", "main", "ws", AgentKind::Claude, "a").unwrap();
        let alive = |pid| pid == 42;
        let pid = |slug| running(&store, "proj", "main", "ws", slug, alive);
        write_lock(&store, "proj", "main", "ws", "a", 42).unwrap();

        rename(&store, "proj", "main", "ws", "a", "b").unwrap();
        assert_eq!((pid("a"), pid("b")), (None, Some(42)));
        let found = find(&store, "proj", "main", "ws", &a.id).unwrap();
        assert_eq!(found.unwrap().slug, "b");

        // A leftover lock at the new name does not make a stopped agent run.
        clear_lock(&store, "proj", "main", "ws", "b");
        write_lock(&store, "proj", "main", "ws", "c", 42).unwrap();
        rename(&store, "proj", "main", "ws", "b", "c").unwrap();
        assert_eq!(pid("c"), None);
    }

    #[test]
    fn list_remove_rename() {
        let (_tmp, store) = setup();
        resolve(&store, "proj", "main", "ws", AgentKind::Claude, "main").unwrap();
        resolve(&store, "proj", "main", "ws", AgentKind::Codex, "review").unwrap();

        let slugs: Vec<_> = list(&store, "proj", "main", "ws")
            .unwrap()
            .into_iter()
            .map(|a| a.slug)
            .collect();
        assert_eq!(slugs, vec!["main", "review"]);

        let renamed = rename(&store, "proj", "main", "ws", "review", "audit").unwrap();
        assert_eq!(renamed.slug, "audit");
        assert_eq!(renamed.kind, AgentKind::Codex);

        remove(&store, "proj", "main", "ws", "main").unwrap();
        assert!(matches!(
            remove(&store, "proj", "main", "ws", "main"),
            Err(Error::NotFound { kind: "agent", .. })
        ));
    }

    #[test]
    fn parse_target_splits_optional_workspace_prefix() {
        assert_eq!(parse_target("main"), (None, "main"));
        assert_eq!(parse_target("ws/main"), (Some("ws"), "main"));
        assert_eq!(
            parse_target("trash/spec-999/main"),
            (Some("trash/spec-999"), "main")
        );
    }

    #[test]
    fn list_in_project_spans_workspaces() {
        let (_tmp, store) = setup(); // proj + main/ws
        crate::workspace::add(&store, "proj", "pinned", "ws2", None).unwrap();
        resolve(&store, "proj", "main", "ws", AgentKind::Claude, "main").unwrap();
        resolve(&store, "proj", "pinned", "ws2", AgentKind::Codex, "review").unwrap();

        let rows: Vec<_> = list_in_project(&store, "proj")
            .unwrap()
            .into_iter()
            .map(|(d, w, a)| (d, w, a.slug))
            .collect();
        assert!(rows.contains(&("main".into(), "ws".into(), "main".into())));
        assert!(rows.contains(&("pinned".into(), "ws2".into(), "review".into())));
    }

    #[test]
    fn close_signals_running_and_clears_lock() {
        let (_tmp, store) = setup();
        write_lock(&store, "proj", "main", "ws", "main", 4242).unwrap();

        use std::cell::Cell;
        let killed = Cell::new(0u32);
        let pid = close(
            &store,
            "proj",
            "main",
            "ws",
            "main",
            |_| true,
            |p| killed.set(p),
        );
        assert_eq!(pid, Some(4242));
        assert_eq!(killed.get(), 4242);
        assert!(
            !store
                .agent_lock_path("proj", "main", "ws", "main")
                .is_file()
        );

        // Not running -> None, kill not called.
        let pid = close(
            &store,
            "proj",
            "main",
            "ws",
            "main",
            |_| true,
            |_| panic!("kill"),
        );
        assert_eq!(pid, None);
    }

    #[test]
    fn rename_collision_errors() {
        let (_tmp, store) = setup();
        resolve(&store, "proj", "main", "ws", AgentKind::Claude, "a").unwrap();
        resolve(&store, "proj", "main", "ws", AgentKind::Claude, "b").unwrap();
        assert!(matches!(
            rename(&store, "proj", "main", "ws", "a", "b"),
            Err(Error::AlreadyExists { kind: "agent", .. })
        ));
    }

    #[test]
    fn resolve_unknown_workspace_errors() {
        let (_tmp, store) = setup();
        assert!(matches!(
            resolve(&store, "proj", "main", "ghost", AgentKind::Claude, "main"),
            Err(Error::NotFound {
                kind: "workspace",
                ..
            })
        ));
    }
}
