use serde::{Deserialize, Serialize};

use crate::error::{Error, Result};
use crate::order::{Arranged, arrange};
use crate::slug::{slugify, title};
use crate::store::{Store, atomic_write, now_rfc3339};

/// A project: a container folder under `~/.mustr/projects/<slug>/`.
///
/// The slug is the folder name and the sole identity — it is not stored in the
/// manifest but derived from the directory, so renaming a project is literally
/// renaming its folder.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Project {
    /// Stable identifier (uuid v7, time-sortable). Survives renames.
    pub id: String,
    /// Folder name; the project's identity. Derived from the directory, not the
    /// manifest.
    #[serde(skip)]
    pub slug: String,
    /// Creation time, RFC3339. Survives renames.
    pub created_at: String,
    /// The project is one workspace: no second one can be added, and the app
    /// shows the two as one. Set with [`set_single_workspace`].
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub single_workspace: bool,
    /// The name to show instead of the slug. Renaming this way moves no folder, so
    /// it works while agents run and their sessions stay resumable.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    /// Place among the projects once the user arranged them.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub order: Option<u32>,
}

impl Project {
    /// What to call it on screen.
    pub fn name(&self) -> &str {
        self.title.as_deref().unwrap_or(&self.slug)
    }
}

impl Arranged for Project {
    const KIND: &'static str = "project";
    fn slug(&self) -> &str {
        &self.slug
    }
    fn place(&mut self) -> &mut Option<u32> {
        &mut self.order
    }
}

/// Creates a project. `input` is slugified into the folder name. Errors if
/// `input` has no slug or the slug is already taken.
pub fn add(store: &Store, input: &str) -> Result<Project> {
    let slug = slugify(input);
    if slug.is_empty() {
        return Err(Error::InvalidName {
            name: input.to_string(),
        });
    }
    let dir = store.project_dir(&slug);
    if dir.exists() {
        return Err(Error::AlreadyExists {
            kind: "project",
            slug,
        });
    }

    let project = Project {
        id: uuid::Uuid::now_v7().to_string(),
        slug,
        created_at: now_rfc3339(),
        single_workspace: false,
        title: None,
        order: None,
    };
    std::fs::create_dir_all(&dir).map_err(|e| Error::io(&dir, e))?;
    write_manifest(store, &project)?;
    Ok(project)
}

/// Lists projects in the user's order (see [`reorder`]), then by slug. Folders without a `project.toml` are ignored.
pub fn list(store: &Store) -> Result<Vec<Project>> {
    let dir = store.projects_dir();
    let entries = match std::fs::read_dir(&dir) {
        Ok(entries) => entries,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(e) => return Err(Error::io(&dir, e)),
    };

    let mut projects = Vec::new();
    for entry in entries {
        let entry = entry.map_err(|e| Error::io(&dir, e))?;
        let Some(slug) = entry.file_name().to_str().map(str::to_string) else {
            continue;
        };
        if store.project_manifest_path(&slug).is_file() {
            projects.push(read_manifest(store, &slug)?);
        }
    }
    projects.sort_by(|a, b| {
        let place = |p: &Project| p.order.unwrap_or(u32::MAX);
        (place(a), &a.slug).cmp(&(place(b), &b.slug))
    });
    Ok(projects)
}

/// Arranges projects: `slugs` come first, in this order, and any project it
/// leaves out keeps its place behind them.
pub fn reorder(store: &Store, slugs: &[String]) -> Result<()> {
    for project in arrange(list(store)?, slugs)? {
        write_manifest(store, &project)?;
    }
    Ok(())
}

/// Removes a project by slug.
pub fn remove(store: &Store, slug: &str) -> Result<()> {
    let dir = store.project_dir(slug);
    if !dir.exists() {
        return Err(Error::NotFound {
            kind: "project",
            slug: slug.to_string(),
        });
    }
    std::fs::remove_dir_all(&dir).map_err(|e| Error::io(&dir, e))?;
    Ok(())
}

/// Renames a project's folder, re-slugging from the new name, and drops its title.
/// Preserves `id` and `created_at`.
pub fn rename(store: &Store, slug: &str, new: &str) -> Result<Project> {
    if !store.project_dir(slug).exists() {
        return Err(Error::NotFound {
            kind: "project",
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
        return set_title(store, slug, "");
    }

    let new_dir = store.project_dir(&new_slug);
    if new_dir.exists() {
        return Err(Error::AlreadyExists {
            kind: "project",
            slug: new_slug,
        });
    }
    std::fs::rename(store.project_dir(slug), &new_dir).map_err(|e| Error::io(&new_dir, e))?;
    set_title(store, &new_slug, "")
}

/// Sets the name to show for a project; a blank one goes back to the slug.
pub fn set_title(store: &Store, slug: &str, input: &str) -> Result<Project> {
    let mut project = read_manifest(store, slug)?;
    let title = title(input, slug);
    if project.title != title {
        project.title = title;
        write_manifest(store, &project)?;
    }
    Ok(project)
}

/// Turns single workspace mode on or off. It can only be turned on while the
/// project has exactly one workspace outside the trash.
pub fn set_single_workspace(store: &Store, slug: &str, on: bool) -> Result<Project> {
    let mut project = read_manifest(store, slug)?;
    if project.single_workspace == on {
        return Ok(project);
    }
    if on {
        let count = crate::workspace::list(store, slug)?.len();
        if count != 1 {
            return Err(Error::NotSingle {
                project: slug.to_string(),
                count,
            });
        }
    }
    project.single_workspace = on;
    write_manifest(store, &project)?;
    Ok(project)
}

/// Errors unless the project exists.
pub(crate) fn ensure_exists(store: &Store, slug: &str) -> Result<()> {
    if store.project_manifest_path(slug).is_file() {
        Ok(())
    } else {
        Err(Error::NotFound {
            kind: "project",
            slug: slug.to_string(),
        })
    }
}

pub(crate) fn read_manifest(store: &Store, slug: &str) -> Result<Project> {
    let path = store.project_manifest_path(slug);
    let raw = match std::fs::read_to_string(&path) {
        Ok(raw) => raw,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            return Err(Error::NotFound {
                kind: "project",
                slug: slug.to_string(),
            });
        }
        Err(e) => return Err(Error::io(&path, e)),
    };
    let mut project: Project =
        toml::from_str(&raw).map_err(|source| Error::TomlRead { path, source })?;
    // slug is not stored; it is the folder name.
    project.slug = slug.to_string();
    Ok(project)
}

fn write_manifest(store: &Store, project: &Project) -> Result<()> {
    let path = store.project_manifest_path(&project.slug);
    let raw = toml::to_string_pretty(project).map_err(|source| Error::TomlWrite {
        path: path.clone(),
        source,
    })?;
    atomic_write(&path, &raw)
}

#[cfg(test)]
mod tests {
    use super::*;
    use time::OffsetDateTime;
    use time::format_description::well_known::Rfc3339;

    fn store() -> (tempfile::TempDir, Store) {
        let tmp = tempfile::tempdir().unwrap();
        let store = Store::new(tmp.path());
        store.ensure().unwrap();
        (tmp, store)
    }

    #[test]
    fn add_creates_dir_and_manifest() {
        let (_tmp, store) = store();

        let project = add(&store, "Fix Login").unwrap();

        assert_eq!(project.slug, "fix-login");
        assert!(!project.id.is_empty());
        assert!(OffsetDateTime::parse(&project.created_at, &Rfc3339).is_ok());

        assert!(store.project_manifest_path("fix-login").is_file());
        // slug is derived from the folder, not stored in the manifest.
        assert_eq!(read_manifest(&store, "fix-login").unwrap(), project);
    }

    #[test]
    fn add_duplicate_slug_errors() {
        let (_tmp, store) = store();
        add(&store, "Fix Login").unwrap();

        // Same name, and a different name that slugifies the same, both collide.
        assert!(matches!(
            add(&store, "Fix Login"),
            Err(Error::AlreadyExists { .. })
        ));
        assert!(matches!(
            add(&store, "fix   login"),
            Err(Error::AlreadyExists { .. })
        ));
    }

    #[test]
    fn add_empty_slug_is_invalid_name() {
        let (_tmp, store) = store();
        assert!(matches!(
            add(&store, "!!! ???"),
            Err(Error::InvalidName { .. })
        ));
    }

    #[test]
    fn list_is_empty_on_fresh_store() {
        let (_tmp, store) = store();
        assert!(list(&store).unwrap().is_empty());
    }

    #[test]
    fn list_returns_projects_sorted_by_slug() {
        let (_tmp, store) = store();
        add(&store, "Zebra").unwrap();
        add(&store, "alpha").unwrap();
        add(&store, "Mango").unwrap();

        let slugs: Vec<_> = list(&store).unwrap().into_iter().map(|p| p.slug).collect();
        assert_eq!(slugs, vec!["alpha", "mango", "zebra"]);
    }

    #[test]
    fn projects_keep_the_order_they_are_put_in() {
        let (_tmp, store) = store();
        for name in ["a", "b", "c"] {
            add(&store, name).unwrap();
        }
        let slugs = || -> Vec<String> {
            let all = list(&store).unwrap().into_iter();
            all.map(|p| p.slug).collect()
        };
        let put = |order: &[&str]| {
            let order: Vec<String> = order.iter().map(|s| s.to_string()).collect();
            reorder(&store, &order)
        };
        put(&["c", "a", "b"]).unwrap();
        assert_eq!(slugs(), ["c", "a", "b"]);

        // New ones go last, and a rename moves nothing.
        add(&store, "0-new").unwrap();
        rename(&store, "a", "z").unwrap();
        assert_eq!(slugs(), ["c", "z", "b", "0-new"]);
        put(&["b"]).unwrap();
        assert_eq!(slugs(), ["b", "c", "z", "0-new"]);

        assert!(matches!(
            put(&["z", "ghost"]),
            Err(Error::NotFound {
                kind: "project",
                ..
            })
        ));
        assert_eq!(slugs(), ["b", "c", "z", "0-new"]);
    }

    #[test]
    fn list_ignores_entries_without_manifest() {
        let (_tmp, store) = store();
        add(&store, "Real").unwrap();
        std::fs::create_dir(store.projects_dir().join("stray-dir")).unwrap();
        std::fs::write(store.projects_dir().join("stray-file"), "x").unwrap();

        let slugs: Vec<_> = list(&store).unwrap().into_iter().map(|p| p.slug).collect();
        assert_eq!(slugs, vec!["real"]);
    }

    #[test]
    fn remove_deletes_the_folder() {
        let (_tmp, store) = store();
        add(&store, "Doomed").unwrap();

        remove(&store, "doomed").unwrap();

        assert!(!store.project_dir("doomed").exists());
        assert!(list(&store).unwrap().is_empty());
    }

    #[test]
    fn remove_unknown_slug_errors() {
        let (_tmp, store) = store();
        assert!(matches!(
            remove(&store, "ghost"),
            Err(Error::NotFound { .. })
        ));
    }

    #[test]
    fn rename_moves_folder_and_preserves_identity() {
        let (_tmp, store) = store();
        let original = add(&store, "Fix Login").unwrap();

        let renamed = rename(&store, "fix-login", "Login Fixes").unwrap();

        assert_eq!(renamed.slug, "login-fixes");
        assert_eq!(renamed.id, original.id);
        assert_eq!(renamed.created_at, original.created_at);
        assert!(!store.project_dir("fix-login").exists());
        assert!(store.project_manifest_path("login-fixes").is_file());
    }

    #[test]
    fn a_title_changes_the_name_but_not_the_folder() {
        let (_tmp, store) = store();
        add(&store, "alpha").unwrap();
        assert_eq!(read_manifest(&store, "alpha").unwrap().name(), "alpha");
        set_title(&store, "alpha", "My App").unwrap();
        let p = read_manifest(&store, "alpha").unwrap();
        assert_eq!((p.name(), p.slug.as_str()), ("My App", "alpha"));
        assert_eq!(set_title(&store, "alpha", " ").unwrap().name(), "alpha");

        // A new folder name is what the user wants to see from then on.
        set_title(&store, "alpha", "My App").unwrap();
        assert_eq!(rename(&store, "alpha", "beta").unwrap().name(), "beta");
        assert!(matches!(
            set_title(&store, "ghost", "x"),
            Err(Error::NotFound { .. })
        ));
    }

    #[test]
    fn rename_to_same_slug_is_a_noop() {
        let (_tmp, store) = store();
        let original = add(&store, "Fix Login").unwrap();

        // Input slugifies back to the existing slug — nothing to move.
        let renamed = rename(&store, "fix-login", "Fix  Login!").unwrap();

        assert_eq!(renamed.slug, "fix-login");
        assert_eq!(renamed.id, original.id);
        assert!(store.project_dir("fix-login").is_dir());
    }

    #[test]
    fn rename_to_taken_slug_errors() {
        let (_tmp, store) = store();
        add(&store, "Alpha").unwrap();
        add(&store, "Beta").unwrap();

        assert!(matches!(
            rename(&store, "alpha", "Beta"),
            Err(Error::AlreadyExists { .. })
        ));
    }

    #[test]
    fn rename_unknown_slug_errors() {
        let (_tmp, store) = store();
        assert!(matches!(
            rename(&store, "ghost", "Whatever"),
            Err(Error::NotFound { .. })
        ));
    }

    #[test]
    fn single_workspace_needs_exactly_one_active_workspace() {
        let (_tmp, store) = store();
        add(&store, "Alpha").unwrap();
        let on = || set_single_workspace(&store, "alpha", true);
        let ws = |slug| crate::workspace::add(&store, "alpha", slug, None).unwrap();

        assert!(matches!(on(), Err(Error::NotSingle { count: 0, .. })));
        ws("one");
        ws("two");
        assert!(matches!(on(), Err(Error::NotSingle { count: 2, .. })));
        assert!(!read_manifest(&store, "alpha").unwrap().single_workspace);

        // What is in the trash does not count.
        crate::workspace::trash(&store, "alpha", "two").unwrap();
        assert!(on().unwrap().single_workspace);
        assert!(read_manifest(&store, "alpha").unwrap().single_workspace);
    }

    #[test]
    fn single_workspace_can_be_repeated_turned_off_and_survives_rename() {
        let (_tmp, store) = store();
        let original = add(&store, "Alpha").unwrap();
        crate::workspace::add(&store, "alpha", "one", None).unwrap();

        set_single_workspace(&store, "alpha", true).unwrap();
        set_single_workspace(&store, "alpha", true).unwrap();
        assert!(rename(&store, "alpha", "Beta").unwrap().single_workspace);

        let off = set_single_workspace(&store, "beta", false).unwrap();
        assert!(!off.single_workspace);
        assert_eq!(off.id, original.id);
        assert!(matches!(
            set_single_workspace(&store, "ghost", true),
            Err(Error::NotFound { .. })
        ));
    }

    #[test]
    fn rename_to_empty_slug_is_invalid_name() {
        let (_tmp, store) = store();
        add(&store, "Alpha").unwrap();
        assert!(matches!(
            rename(&store, "alpha", "!!!"),
            Err(Error::InvalidName { .. })
        ));
    }
}
