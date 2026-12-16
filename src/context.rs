use std::path::Path;

use crate::store::{Store, WORKSPACES};

/// Where the current working directory sits inside the data root: which project
/// and workspace (each present only if the path reaches that level and the
/// corresponding entity actually exists).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Context {
    pub project: Option<String>,
    pub workspace: Option<String>,
}

/// Derives the [`Context`] from `cwd` relative to the store's `projects/` dir.
///
/// Pure over `(store, cwd)` — it reads the filesystem but never the process cwd,
/// so it is testable with arbitrary paths. Components below the workspace (e.g.
/// inside `src/<repo>/`) are ignored.
pub fn context_from(store: &Store, cwd: &Path) -> Context {
    let empty = Context::default();
    let (Ok(projects), Ok(cwd)) = (store.projects_dir().canonicalize(), cwd.canonicalize()) else {
        return empty;
    };
    let Ok(rest) = cwd.strip_prefix(&projects) else {
        return empty;
    };
    let comps: Vec<String> = rest
        .components()
        .filter_map(|c| match c {
            std::path::Component::Normal(s) => s.to_str().map(str::to_string),
            _ => None,
        })
        .collect();

    let project = match comps.first() {
        Some(p) if store.project_manifest_path(p).is_file() => p.clone(),
        _ => return empty,
    };
    // Not in the trash: nothing works on a workspace there.
    let workspace = match (comps.get(1), comps.get(2)) {
        (Some(dir), Some(ws))
            if dir == WORKSPACES && store.workspace_manifest_path(&project, ws).is_file() =>
        {
            Some(ws.clone())
        }
        _ => None,
    };

    Context {
        project: Some(project),
        workspace,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn setup() -> (tempfile::TempDir, Store) {
        let tmp = tempfile::tempdir().unwrap();
        let store = Store::new(tmp.path());
        store.ensure().unwrap();
        crate::project::add(&store, "proj").unwrap();
        crate::workspace::add(&store, "proj", "ws", None).unwrap();
        (tmp, store)
    }

    #[test]
    fn full_workspace_path() {
        let (_tmp, store) = setup();
        let ctx = context_from(&store, &store.workspace_path("proj", "ws"));
        assert_eq!(ctx.project.as_deref(), Some("proj"));
        assert_eq!(ctx.workspace.as_deref(), Some("ws"));
    }

    #[test]
    fn project_only() {
        let (_tmp, store) = setup();
        let ctx = context_from(&store, &store.project_dir("proj"));
        assert_eq!(ctx.project.as_deref(), Some("proj"));
        assert_eq!(ctx.workspace, None);
    }

    #[test]
    fn between_project_and_workspace_is_the_project() {
        let (_tmp, store) = setup();
        let ctx = context_from(&store, &store.workspaces_dir("proj"));
        assert_eq!(ctx.project.as_deref(), Some("proj"));
        assert_eq!(ctx.workspace, None);
    }

    #[test]
    fn deeper_than_workspace_is_clamped() {
        let (_tmp, store) = setup();
        let deep = store.workspace_path("proj", "ws").join("src");
        let ctx = context_from(&store, &deep);
        assert_eq!(ctx.project.as_deref(), Some("proj"));
        assert_eq!(ctx.workspace.as_deref(), Some("ws"));
    }

    #[test]
    fn a_trashed_workspace_is_only_the_project() {
        let (_tmp, store) = setup();
        crate::workspace::trash(&store, "proj", "ws").unwrap();
        crate::workspace::add(&store, "proj", "ws", None).unwrap();
        let ctx = context_from(&store, &store.trash_dir("proj").join("ws"));
        assert_eq!(ctx.project.as_deref(), Some("proj"));
        assert_eq!(ctx.workspace, None);
    }

    #[test]
    fn at_root_is_empty() {
        let (_tmp, store) = setup();
        assert_eq!(context_from(&store, store.root()), Context::default());
    }

    #[test]
    fn outside_root_is_empty() {
        let (tmp, store) = setup();
        let outside = tmp.path().parent().unwrap();
        assert_eq!(context_from(&store, outside), Context::default());
    }

    #[test]
    fn unknown_project_component_is_empty() {
        let (_tmp, store) = setup();
        let ghost = store.project_dir("ghost");
        std::fs::create_dir_all(&ghost).unwrap();
        assert_eq!(context_from(&store, &ghost), Context::default());
    }
}
