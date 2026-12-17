//! C bridge for the macOS app: one function that takes a JSON request and
//! returns a JSON reply. The app never touches mustr's files itself, so every
//! rule about them stays in the library.

use std::ffi::{CStr, CString, c_char};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::time::Duration;

use mustr::activity::Activity;
use mustr::agent::{self, AgentKind, process_alive};
use mustr::config::{Config, ProjectConfig};
use mustr::context::Context;
use mustr::mount::{self, Materialize};
use mustr::slug::slugify;
use mustr::status::{self, Status};
use mustr::workspace;
use mustr::{Store, activity, project, source};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

type Outcome<T> = Result<T, String>;

/// A workspace's address.
#[derive(Debug, Deserialize)]
struct Target {
    project: String,
    workspace: String,
}

#[derive(Debug, Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
enum Request {
    /// The whole tree. File reads only, so it is cheap enough for every refresh.
    Snapshot,
    /// One workspace in detail, including its worktree branches (runs git).
    Workspace(Target),
    /// A project's sources, and which of them can be worktrees (runs git).
    Sources {
        project: String,
    },
    AddProject {
        name: String,
    },
    /// Sets the name to show. The folder stays, so agents may run.
    RenameProject {
        project: String,
        name: String,
    },
    /// Limits a project to the one workspace it has, or lifts the limit.
    SetSingleWorkspace {
        project: String,
        on: bool,
    },
    /// Arranges the projects, given all their slugs.
    ReorderProjects {
        projects: Vec<String>,
    },
    /// Arranges a project's workspaces, given all their slugs.
    ReorderWorkspaces {
        project: String,
        workspaces: Vec<String>,
    },
    AddSource {
        project: String,
        path: String,
    },
    RemoveSource {
        project: String,
        slug: String,
    },
    AddWorkspace {
        project: String,
        name: String,
        #[serde(default)]
        description: String,
        /// Source slugs to cut worktrees from.
        #[serde(default)]
        worktrees: Vec<String>,
        /// Source slugs to symlink.
        #[serde(default)]
        links: Vec<String>,
        /// Kind of the `main` agent.
        agent: String,
    },
    /// Sets the name to show. The folder stays, so agents may run.
    RenameWorkspace {
        #[serde(flatten)]
        target: Target,
        name: String,
    },
    DescribeWorkspace {
        #[serde(flatten)]
        target: Target,
        description: String,
    },
    TrashWorkspace(Target),
    AddAgent {
        #[serde(flatten)]
        target: Target,
        /// Empty: the kind, numbered if that is taken.
        #[serde(default)]
        name: String,
        kind: String,
    },
    /// Takes the request to open the agent, given its id; only one caller gets it.
    TakeStart {
        #[serde(flatten)]
        target: Target,
        agent: String,
    },
    /// Records what an agent does, for kinds whose state the app sees itself.
    MarkAgent {
        #[serde(flatten)]
        target: Target,
        /// Its id, which a rename does not change.
        agent: String,
        activity: String,
    },
    /// Stops the agent first if it runs.
    RemoveAgent {
        #[serde(flatten)]
        target: Target,
        agent: String,
    },
    RenameAgent {
        #[serde(flatten)]
        target: Target,
        agent: String,
        name: String,
    },
    /// Arranges a workspace's agents, given all their slugs.
    ReorderAgents {
        #[serde(flatten)]
        target: Target,
        agents: Vec<String>,
    },
}

#[derive(Serialize)]
struct ProjectView {
    slug: String,
    /// What to call it on screen.
    name: String,
    default_agent: String,
    single_workspace: bool,
    workspaces: Vec<WorkspaceView>,
}

#[derive(Serialize)]
struct WorkspaceView {
    /// Survives renames, so the app keys its state on it.
    id: String,
    slug: String,
    /// What to call it on screen.
    name: String,
    description: Option<String>,
    path: String,
    agents: Vec<AgentView>,
}

#[derive(Serialize)]
struct AgentView {
    id: String,
    slug: String,
    kind: &'static str,
    session_id: Option<String>,
    /// The live pid holding the agent, wherever it was started.
    pid: Option<u32>,
    activity: Option<&'static str>,
    /// Someone asked the app to open it.
    start_requested: bool,
}

fn handle(store: &Store, request: Request) -> Outcome<Value> {
    match request {
        Request::Snapshot => snapshot(store),
        Request::Workspace(t) => detail(store, t),
        Request::Sources { project } => {
            let sources = source::list(store, &project).map_err(text)?;
            Ok(sources
                .into_iter()
                .map(|s| {
                    json!({
                        "slug": s.slug,
                        "path": s.path,
                        "git": mount::is_git_worktree(&s.path),
                    })
                })
                .collect())
        }
        Request::AddProject { name } => {
            let p = project::add(store, &name).map_err(text)?;
            Ok(json!({ "slug": p.slug }))
        }
        Request::RenameProject { project, name } => {
            project::set_title(store, &project, &name).map_err(text)?;
            Ok(Value::Null)
        }
        Request::SetSingleWorkspace { project, on } => {
            project::set_single_workspace(store, &project, on).map_err(text)?;
            Ok(Value::Null)
        }
        Request::ReorderProjects { projects } => {
            project::reorder(store, &projects).map_err(text)?;
            Ok(Value::Null)
        }
        Request::ReorderWorkspaces {
            project,
            workspaces,
        } => {
            workspace::reorder(store, &project, &workspaces).map_err(text)?;
            Ok(Value::Null)
        }
        Request::AddSource { project, path } => {
            let s = source::add(store, &project, &path, None).map_err(text)?;
            Ok(json!({ "slug": s.slug }))
        }
        Request::RemoveSource { project, slug } => {
            source::remove(store, &project, &slug).map_err(text)?;
            Ok(Value::Null)
        }
        Request::AddWorkspace {
            project,
            name,
            description,
            worktrees,
            links,
            agent,
        } => add_workspace(
            store,
            &project,
            &name,
            &description,
            &worktrees,
            &links,
            &agent,
        ),
        Request::RenameWorkspace { target: t, name } => {
            workspace::set_title(store, &t.project, &t.workspace, &name).map_err(text)?;
            Ok(Value::Null)
        }
        Request::DescribeWorkspace {
            target: t,
            description,
        } => {
            workspace::rename(store, &t.project, &t.workspace, None, Some(&description))
                .map_err(text)?;
            Ok(Value::Null)
        }
        Request::TrashWorkspace(t) => {
            ensure_stopped(store, &t)?;
            let slug = workspace::trash(store, &t.project, &t.workspace).map_err(text)?;
            Ok(json!({ "slug": slug }))
        }
        Request::AddAgent {
            target: t,
            name,
            kind,
        } => {
            let kind = parse_kind(&kind)?;
            let slug = if name.is_empty() {
                free_name(store, &t, kind)?
            } else {
                slugify(&name)
            };
            if slug.is_empty() {
                return Err(format!("'{name}' is not a valid name"));
            }
            let a = agent::resolve(store, &t.project, &t.workspace, kind, &slug).map_err(text)?;
            Ok(json!({ "slug": a.slug }))
        }
        Request::TakeStart { target: t, agent } => {
            let taken = agent::take_start(store, &t.project, &t.workspace, &agent).map_err(text)?;
            Ok(json!({
                "taken": taken.is_some(),
                "prompt": taken.and_then(|s| s.prompt).unwrap_or_default(),
            }))
        }
        Request::MarkAgent {
            target: t,
            agent,
            activity,
        } => {
            let state = Activity::parse(&activity)
                .ok_or_else(|| format!("unknown activity '{activity}'"))?;
            let agent = agent::find(store, &t.project, &t.workspace, &agent)
                .map_err(text)?
                .ok_or_else(|| format!("no agent with id {agent}"))?;
            let path = store.agent_state_path(&t.project, &t.workspace, &agent.id);
            activity::mark(&path, state).map_err(text)?;
            Ok(Value::Null)
        }
        Request::RemoveAgent { target: t, agent } => {
            let pid = agent::running(store, &t.project, &t.workspace, &agent, process_alive);
            if let Some(pid) = pid
                && !agent::terminate(pid, Duration::from_secs(3))
            {
                return Err(format!("agent '{agent}' (pid {pid}) does not stop"));
            }
            agent::remove(store, &t.project, &t.workspace, &agent).map_err(text)?;
            Ok(Value::Null)
        }
        Request::RenameAgent {
            target: t,
            agent,
            name,
        } => {
            let a = agent::rename(store, &t.project, &t.workspace, &agent, &name).map_err(text)?;
            Ok(json!({ "slug": a.slug }))
        }
        Request::ReorderAgents { target: t, agents } => {
            agent::reorder(store, &t.project, &t.workspace, &agents).map_err(text)?;
            Ok(Value::Null)
        }
    }
}

fn snapshot(store: &Store) -> Outcome<Value> {
    let global = Config::load(store).map_err(text)?.default_agent;
    let mut projects = Vec::new();
    for p in project::list(store).map_err(text)? {
        let mut workspaces = Vec::new();
        for ws in workspace::list(store, &p.slug).map_err(text)? {
            let agents = agent::list(store, &p.slug, &ws.slug)
                .map_err(text)?
                .into_iter()
                .map(|a| agent_view(store, &p.slug, &ws.slug, a))
                .collect();
            let path = store.workspace_path(&p.slug, &ws.slug);
            workspaces.push(WorkspaceView {
                name: ws.name().to_string(),
                path: path.to_string_lossy().into_owned(),
                id: ws.id,
                slug: ws.slug,
                description: ws.description,
                agents,
            });
        }
        let default_agent = ProjectConfig::load(store, &p.slug)
            .map_err(text)?
            .default_agent
            .or_else(|| global.clone())
            .unwrap_or_else(|| "claude".to_string());
        projects.push(ProjectView {
            name: p.name().to_string(),
            slug: p.slug,
            default_agent,
            single_workspace: p.single_workspace,
            workspaces,
        });
    }
    serde_json::to_value(json!({ "projects": projects })).map_err(|e| e.to_string())
}

fn agent_view(store: &Store, project: &str, ws: &str, a: agent::Agent) -> AgentView {
    let pid = agent::running(store, project, ws, &a.slug, process_alive);
    AgentView {
        // A killed agent leaves its last state behind; it means nothing now.
        activity: pid
            .and_then(|_| activity::read(store, project, ws, &a.id))
            .map(|s| s.as_str()),
        pid,
        start_requested: agent::start_requested(store, project, ws, &a.id),
        id: a.id,
        slug: a.slug,
        session_id: a.session_id,
        kind: a.kind.as_str(),
    }
}

fn detail(store: &Store, t: Target) -> Outcome<Value> {
    let ctx = Context {
        project: Some(t.project),
        workspace: Some(t.workspace),
    };
    let Status::Workspace(ws) = status::build(store, &ctx, process_alive).map_err(text)? else {
        return Err("not a workspace".into());
    };
    Ok(json!({
        "sources": ws.sources.iter().map(|s| json!({
            "slug": s.slug, "kind": s.kind, "detail": s.detail,
        })).collect::<Vec<_>>(),
        "artifacts": ws.artifacts,
    }))
}

/// Creates a workspace with its sources and its `main` agent record. All or
/// nothing: a failed worktree removes the half-made workspace, so the same name
/// can be tried again.
fn add_workspace(
    store: &Store,
    project: &str,
    name: &str,
    description: &str,
    worktrees: &[String],
    links: &[String],
    kind: &str,
) -> Outcome<Value> {
    let kind = parse_kind(kind)?;
    let description = Some(description.trim())
        .filter(|d| !d.is_empty())
        .map(str::to_string);
    let ws = workspace::add(store, project, name, description).map_err(text)?;
    let slug = &ws.slug;

    let fill = || -> Outcome<()> {
        for s in worktrees {
            let mode = Materialize::Worktree {
                branch: None,
                base: None,
            };
            mount::add(store, project, slug, s, mode).map_err(text)?;
        }
        for s in links {
            mount::add(store, project, slug, s, Materialize::Link).map_err(text)?;
        }
        agent::resolve(store, project, slug, kind, "main").map_err(text)?;
        Ok(())
    };
    if let Err(e) = fill() {
        let _ = workspace::delete(store, project, slug);
        return Err(e);
    }
    Ok(json!({ "id": ws.id, "slug": slug }))
}

/// Trashing a workspace changes its path, which would pull the working directory
/// out from under a live agent.
fn ensure_stopped(store: &Store, t: &Target) -> Outcome<()> {
    let running = agent::running_in(store, &t.project, &t.workspace, process_alive);
    match running.map_err(text)?.first() {
        Some((slug, _)) => Err(format!("agent '{slug}' is running, stop it first")),
        None => Ok(()),
    }
}

/// A name nobody uses for another agent of `kind`: `codex`, then `codex-2`, …
fn free_name(store: &Store, t: &Target, kind: AgentKind) -> Outcome<String> {
    let agents = agent::list(store, &t.project, &t.workspace).map_err(text)?;
    let kind = kind.as_str();
    let names = std::iter::once(kind.to_string()).chain((2..).map(|n| format!("{kind}-{n}")));
    let free = |name: &String| !agents.iter().any(|a| &a.slug == name);
    Ok(names.into_iter().find(free).expect("names never run out"))
}

fn parse_kind(kind: &str) -> Outcome<AgentKind> {
    AgentKind::parse(kind).ok_or_else(|| format!("unknown agent type '{kind}'"))
}

fn text(e: mustr::Error) -> String {
    e.to_string()
}

/// Runs a raw request. Never fails: problems come back as `{"error": …}`.
fn call(root: &str, request: &str) -> String {
    let run = || -> Outcome<Value> {
        let request = serde_json::from_str(request).map_err(|e| format!("bad request: {e}"))?;
        let store = Store::new(root);
        store.ensure().map_err(text)?;
        handle(&store, request)
    };
    // A panic must not unwind into Swift.
    let reply = match catch_unwind(AssertUnwindSafe(run)) {
        Ok(Ok(value)) => json!({ "ok": value }),
        Ok(Err(message)) => json!({ "error": message }),
        Err(_) => json!({ "error": "internal error in mustr" }),
    };
    reply.to_string()
}

/// Runs a JSON request; see `include/mustr.h`.
///
/// # Safety
/// `root` and `request` must be valid NUL-terminated strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mustr_call(root: *const c_char, request: *const c_char) -> *mut c_char {
    // SAFETY: guaranteed by the caller.
    let (root, request) = unsafe { (CStr::from_ptr(root), CStr::from_ptr(request)) };
    let reply = call(&root.to_string_lossy(), &request.to_string_lossy());
    // serde_json escapes NUL, so the reply can't contain one.
    CString::new(reply).unwrap_or_default().into_raw()
}

/// Frees a reply of [`mustr_call`].
///
/// # Safety
/// `reply` must come from [`mustr_call`] and not be freed yet. Null is allowed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mustr_free(reply: *mut c_char) {
    if !reply.is_null() {
        // SAFETY: guaranteed by the caller.
        drop(unsafe { CString::from_raw(reply) });
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::{Path, PathBuf};
    use std::process::Command;

    struct Root(tempfile::TempDir);

    impl Root {
        fn new() -> Self {
            Root(tempfile::tempdir().unwrap())
        }

        fn raw(&self, request: Value) -> Value {
            let root = self.0.path().join("data");
            serde_json::from_str(&call(root.to_str().unwrap(), &request.to_string())).unwrap()
        }

        fn ok(&self, request: Value) -> Value {
            let reply = self.raw(request);
            assert!(reply.get("error").is_none(), "{reply}");
            reply["ok"].clone()
        }

        fn err(&self, request: Value) -> String {
            self.raw(request)["error"].as_str().unwrap().to_string()
        }

        fn store(&self) -> Store {
            Store::new(self.0.path().join("data"))
        }

        fn repo(&self, name: &str) -> PathBuf {
            let path = self.0.path().join(name);
            std::fs::create_dir_all(&path).unwrap();
            git(&path, &["init", "-q", "-b", "main"]);
            git(&path, &["config", "user.email", "t@example.com"]);
            git(&path, &["config", "user.name", "Test"]);
            git(&path, &["commit", "-q", "--allow-empty", "-m", "init"]);
            path
        }
    }

    fn git(dir: &Path, args: &[&str]) {
        let status = Command::new("git").current_dir(dir).args(args).status();
        assert!(status.unwrap().success(), "git {args:?}");
    }

    #[test]
    fn empty_root_has_no_projects() {
        let root = Root::new();
        assert_eq!(root.ok(json!({"op": "snapshot"})), json!({"projects": []}));
    }

    #[test]
    fn creates_a_workspace_with_worktree_and_agent() {
        let root = Root::new();
        let repo = root.repo("backend");
        root.ok(json!({"op": "add_project", "name": "Web App"}));
        root.ok(json!({"op": "add_source", "project": "web-app", "path": repo}));
        let sources = root.ok(json!({"op": "sources", "project": "web-app"}));
        assert_eq!(sources[0]["slug"], "backend");
        assert_eq!(sources[0]["git"], true);

        let made = root.ok(json!({
            "op": "add_workspace", "project": "web-app", "name": "Починить логин",
            "description": " fix it ", "worktrees": ["backend"], "agent": "codex",
        }));
        assert_eq!(made["slug"], "починить-логин");

        let snap = root.ok(json!({"op": "snapshot"}));
        let ws = &snap["projects"][0]["workspaces"][0];
        assert_eq!(ws["id"], made["id"]);
        assert_eq!(ws["description"], "fix it");
        assert_eq!(ws["agents"][0]["slug"], "main");
        assert_eq!(ws["agents"][0]["kind"], "codex");
        assert_eq!(ws["agents"][0]["pid"], Value::Null);
        assert_eq!(snap["projects"][0]["default_agent"], "claude");

        let detail = root.ok(json!({
            "op": "workspace", "project": "web-app", "workspace": "починить-логин",
        }));
        assert_eq!(detail["sources"][0]["kind"], "worktree");
        assert_eq!(detail["sources"][0]["detail"], "починить-логин");
    }

    #[test]
    fn a_project_can_be_limited_to_its_single_workspace() {
        let root = Root::new();
        let single = |on: bool| json!({"op": "set_single_workspace", "project": "p", "on": on});
        let add = |name: &str| json!({"op": "add_workspace", "project": "p", "name": name, "agent": "claude"});
        let shown =
            || root.ok(json!({"op": "snapshot"}))["projects"][0]["single_workspace"].clone();
        root.ok(json!({"op": "add_project", "name": "p"}));
        assert!(root.err(single(true)).contains("exactly one"));
        root.ok(add("x"));
        assert_eq!(shown(), false);

        root.ok(single(true));
        assert_eq!(shown(), true);
        assert!(root.err(add("y")).contains("single workspace"));

        root.ok(single(false));
        assert_eq!(shown(), false);
        root.ok(add("y"));
    }

    #[test]
    fn projects_and_workspaces_can_be_arranged() {
        let root = Root::new();
        for p in ["p", "q"] {
            root.ok(json!({"op": "add_project", "name": p}));
        }
        for w in ["x", "y"] {
            root.ok(json!({"op": "add_workspace", "project": "p", "name": w, "agent": "claude"}));
        }
        root.ok(json!({"op": "reorder_projects", "projects": ["q", "p"]}));
        root.ok(json!({"op": "reorder_workspaces", "project": "p", "workspaces": ["y", "x"]}));
        let snap = root.ok(json!({"op": "snapshot"}));
        assert_eq!(snap["projects"][0]["slug"], "q");
        assert_eq!(snap["projects"][1]["workspaces"][0]["slug"], "y");
        root.err(json!({"op": "reorder_projects", "projects": ["ghost"]}));
        root.err(json!({"op": "reorder_workspaces", "project": "p", "workspaces": ["ghost"]}));
    }

    #[test]
    fn failed_source_leaves_no_workspace_behind() {
        let root = Root::new();
        let repo = root.repo("backend");
        root.ok(json!({"op": "add_project", "name": "p"}));
        root.ok(json!({"op": "add_source", "project": "p", "path": repo}));
        root.err(json!({
            "op": "add_workspace", "project": "p", "name": "x",
            "worktrees": ["backend", "ghost"], "agent": "claude",
        }));
        let snap = root.ok(json!({"op": "snapshot"}));
        assert_eq!(snap["projects"][0]["workspaces"], json!([]));
        // Only the repo itself is left registered.
        let out = Command::new("git")
            .current_dir(&repo)
            .args(["worktree", "list"])
            .output()
            .unwrap();
        assert_eq!(String::from_utf8_lossy(&out.stdout).lines().count(), 1);
    }

    #[test]
    fn a_running_agent_pins_its_workspace() {
        let root = Root::new();
        root.ok(json!({"op": "add_project", "name": "p"}));
        root.ok(json!({"op": "add_workspace", "project": "p", "name": "x", "agent": "claude"}));
        let store = root.store();
        agent::write_lock(&store, "p", "x", "main", std::process::id()).unwrap();
        let id = agent::list(&store, "p", "x").unwrap()[0].id.clone();
        activity::mark(
            &store.agent_state_path("p", "x", &id),
            activity::Activity::Waiting,
        )
        .unwrap();

        let snap = root.ok(json!({"op": "snapshot"}));
        let a = &snap["projects"][0]["workspaces"][0]["agents"][0];
        assert_eq!(a["pid"], std::process::id());
        assert_eq!(a["activity"], "waiting");

        let target = json!({"project": "p", "workspace": "x"});
        let with = |extra: Value| {
            let mut v = target.clone();
            v.as_object_mut()
                .unwrap()
                .extend(extra.as_object().unwrap().clone());
            v
        };
        root.ok(with(
            json!({"op": "mark_agent", "agent": id, "activity": "working"}),
        ));
        let snap = root.ok(json!({"op": "snapshot"}));
        let a = &snap["projects"][0]["workspaces"][0]["agents"][0];
        assert_eq!(a["activity"], "working");
        root.err(with(
            json!({"op": "mark_agent", "agent": id, "activity": "busy"}),
        ));
        root.err(with(
            json!({"op": "mark_agent", "agent": "ghost", "activity": "done"}),
        ));

        let trashed = root.err(with(json!({"op": "trash_workspace"})));
        assert!(trashed.contains("is running"));
        // These move nothing.
        root.ok(with(json!({"op": "rename_workspace", "name": "Fix Y"})));
        root.ok(with(
            json!({"op": "describe_workspace", "description": "d"}),
        ));
        root.ok(json!({"op": "rename_project", "project": "p", "name": "My P"}));
        let snap = root.ok(json!({"op": "snapshot"}));
        let p = &snap["projects"][0];
        assert_eq!((&p["slug"], &p["name"]), (&json!("p"), &json!("My P")));
        let ws = &p["workspaces"][0];
        assert_eq!((&ws["slug"], &ws["name"]), (&json!("x"), &json!("Fix Y")));
        assert_eq!(ws["description"], "d");

        agent::clear_lock(&store, "p", "x", "main");
        let snap = root.ok(json!({"op": "snapshot"}));
        let a = &snap["projects"][0]["workspaces"][0]["agents"][0];
        assert_eq!(a["activity"], Value::Null, "stale state is hidden");
        root.ok(with(json!({"op": "trash_workspace"})));
        let snap = root.ok(json!({"op": "snapshot"}));
        assert_eq!(snap["projects"][0]["workspaces"], json!([]));
    }

    #[test]
    fn agents_can_be_added_and_removed() {
        let root = Root::new();
        root.ok(json!({"op": "add_project", "name": "p"}));
        root.ok(json!({"op": "add_workspace", "project": "p", "name": "x", "agent": "claude"}));
        let t = |op: &str, k: &str, v: &str| json!({"op": op, "project": "p", "workspace": "x", k: v, "kind": "codex"});
        root.ok(t("add_agent", "name", "Review"));
        let snap = root.ok(json!({"op": "snapshot"}));
        let agents = &snap["projects"][0]["workspaces"][0]["agents"];
        assert_eq!(agents.as_array().unwrap().len(), 2);
        root.ok(t("remove_agent", "agent", "review"));
        root.err(t("remove_agent", "agent", "review"));
        root.err(t("add_agent", "name", "!!!"));
    }

    #[test]
    fn a_requested_start_shows_up_and_is_taken_once() {
        let root = Root::new();
        root.ok(json!({"op": "add_project", "name": "p"}));
        root.ok(json!({"op": "add_workspace", "project": "p", "name": "x", "agent": "claude"}));
        let shown = || {
            let snap = root.ok(json!({"op": "snapshot"}));
            snap["projects"][0]["workspaces"][0]["agents"][0].clone()
        };
        assert_eq!(shown()["start_requested"], false);
        let store = root.store();
        let kind = AgentKind::Claude;
        agent::request_start(&store, "p", "x", kind, "main", Some("go")).unwrap();
        assert_eq!(shown()["start_requested"], true);
        let take =
            json!({"op": "take_start", "project": "p", "workspace": "x", "agent": shown()["id"]});
        assert_eq!(
            root.ok(take.clone()),
            json!({"taken": true, "prompt": "go"})
        );
        assert_eq!(root.ok(take), json!({"taken": false, "prompt": ""}));
        assert_eq!(shown()["start_requested"], false);
    }

    #[test]
    fn removing_a_running_agent_stops_it() {
        let root = Root::new();
        root.ok(json!({"op": "add_project", "name": "p"}));
        root.ok(json!({"op": "add_workspace", "project": "p", "name": "x", "agent": "claude"}));
        let mut child = std::process::Command::new("sleep")
            .arg("60")
            .spawn()
            .unwrap();
        let store = root.store();
        agent::write_lock(&store, "p", "x", "main", child.id()).unwrap();
        let waiter = std::thread::spawn(move || child.wait().unwrap());
        root.ok(json!({"op": "remove_agent", "project": "p", "workspace": "x", "agent": "main"}));
        assert!(!waiter.join().unwrap().success());
        assert!(agent::list(&store, "p", "x").unwrap().is_empty());
        assert!(!store.agent_lock_path("p", "x", "main").exists());
    }

    #[test]
    fn agents_can_be_named_automatically_renamed_and_arranged() {
        let root = Root::new();
        root.ok(json!({"op": "add_project", "name": "p"}));
        root.ok(json!({"op": "add_workspace", "project": "p", "name": "x", "agent": "claude"}));
        let run = |op: &str, extra: Value| {
            let mut v = json!({"op": op, "project": "p", "workspace": "x"});
            v.as_object_mut()
                .unwrap()
                .extend(extra.as_object().unwrap().clone());
            root.raw(v)
        };
        let agents = || {
            let snap = root.ok(json!({"op": "snapshot"}));
            let list = snap["projects"][0]["workspaces"][0]["agents"].clone();
            let slugs = list.as_array().unwrap().iter();
            slugs
                .map(|a| a["slug"].as_str().unwrap().to_string())
                .collect::<Vec<_>>()
        };
        let added = run("add_agent", json!({"kind": "codex"}));
        assert_eq!(added["ok"]["slug"], "codex");
        let added = run("add_agent", json!({"kind": "codex"}));
        assert_eq!(added["ok"]["slug"], "codex-2");

        let store = root.store();
        agent::write_lock(&store, "p", "x", "codex", std::process::id()).unwrap();
        let renamed = run("rename_agent", json!({"agent": "codex", "name": "Review"}));
        assert_eq!(renamed["ok"]["slug"], "review");
        let snap = root.ok(json!({"op": "snapshot"}));
        let a = &snap["projects"][0]["workspaces"][0]["agents"][1];
        assert_eq!(a["pid"], std::process::id(), "still running");

        run(
            "reorder_agents",
            json!({"agents": ["codex-2", "main", "review"]}),
        );
        assert_eq!(agents(), ["codex-2", "main", "review"]);
        let taken = run("rename_agent", json!({"agent": "main", "name": "review"}));
        assert!(taken["error"].as_str().unwrap().contains("exists"));
    }

    #[test]
    fn bad_requests_come_back_as_errors() {
        let root = Root::new();
        assert!(root.err(json!({"op": "nope"})).contains("bad request"));
        assert!(
            root.err(json!({"op": "sources", "project": "ghost"}))
                .contains("not found")
        );
    }

    #[test]
    fn c_entry_point_roundtrips() {
        let tmp = tempfile::tempdir().unwrap();
        let root = CString::new(tmp.path().to_str().unwrap()).unwrap();
        let request = CString::new(r#"{"op":"snapshot"}"#).unwrap();
        unsafe {
            let reply = mustr_call(root.as_ptr(), request.as_ptr());
            assert_eq!(
                CStr::from_ptr(reply).to_str().unwrap(),
                r#"{"ok":{"projects":[]}}"#
            );
            mustr_free(reply);
            mustr_free(std::ptr::null_mut());
        }
    }
}
