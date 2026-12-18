//! Puts an installed app bundle to use from everywhere: the `mustr` command on
//! `PATH`, and the skill that teaches coding agents to use it. Only links are
//! made, so replacing the app updates both.

use std::path::{Path, PathBuf};

use crate::error::{Error, Result};

/// What happened to one link.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Outcome {
    /// Made, or pointed at this app.
    Linked,
    /// It was right already.
    Unchanged,
    /// Something that is not ours is there, and it stays.
    Taken,
}

/// The `.app` that holds `exe` (`<app>/Contents/Helpers/mustr`), if one does.
pub fn bundle_of(exe: &Path) -> Option<&Path> {
    let helpers = exe.parent()?;
    let contents = helpers.parent()?;
    let app = contents.parent()?;
    let inside = helpers.ends_with("Contents/Helpers") && app.extension()? == "app";
    inside.then_some(app)
}

/// `open`, which starts the app. It hands its own environment over, and the app
/// passes it on to every agent, so nothing of the caller's may be left in it:
/// a proxy set for one agent would otherwise reach all the others.
pub fn opener() -> std::process::Command {
    let mut open = std::process::Command::new("/usr/bin/open");
    open.env_clear();
    for name in ["HOME", "USER"] {
        if let Some(value) = std::env::var_os(name) {
            open.env(name, value);
        }
    }
    open.env("PATH", "/usr/bin:/bin:/usr/sbin:/sbin");
    open
}

/// Links the command into `<home>/.local/bin`, and the skill into each of
/// `agent_homes` (such as `~/.claude`) that exists.
pub fn run(app: &Path, home: &Path, agent_homes: &[PathBuf]) -> Result<Vec<(PathBuf, Outcome)>> {
    let contents = app.join("Contents");
    let mut links = vec![(
        contents.join("Helpers/mustr"),
        home.join(".local/bin/mustr"),
    )];
    for agent in agent_homes.iter().filter(|h| h.is_dir()) {
        links.push((
            contents.join("Resources/skills/mustr"),
            agent.join("skills/mustr"),
        ));
    }
    links
        .into_iter()
        .map(|(target, at)| link(&target, &at).map(|outcome| (at, outcome)))
        .collect()
}

fn link(target: &Path, at: &Path) -> Result<Outcome> {
    if let Ok(old) = std::fs::read_link(at) {
        if old == target {
            return Ok(Outcome::Unchanged);
        }
        // Another copy of the app, or a link to nowhere, is fine to replace.
        let ours = old.to_string_lossy().contains("/mustr.app/Contents/");
        if !ours && at.exists() {
            return Ok(Outcome::Taken);
        }
    } else if at.symlink_metadata().is_ok() {
        return Ok(Outcome::Taken);
    }
    if let Some(parent) = at.parent() {
        std::fs::create_dir_all(parent).map_err(|e| Error::io(parent, e))?;
    }
    // Renamed into place, so the command never goes missing in between.
    let tmp = at.with_extension(format!("{}.tmp", std::process::id()));
    let _ = std::fs::remove_file(&tmp);
    symlink(target, &tmp).map_err(|e| Error::io(&tmp, e))?;
    std::fs::rename(&tmp, at).map_err(|e| Error::io(at, e))?;
    Ok(Outcome::Linked)
}

#[cfg(unix)]
fn symlink(target: &Path, at: &Path) -> std::io::Result<()> {
    std::os::unix::fs::symlink(target, at)
}

#[cfg(not(unix))]
fn symlink(_: &Path, _: &Path) -> std::io::Result<()> {
    Err(std::io::ErrorKind::Unsupported.into())
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;

    #[test]
    fn opener_keeps_nothing_of_the_callers_environment() {
        // Set for sure in a test run, and not among the three that stay.
        assert!(std::env::var_os("CARGO_MANIFEST_DIR").is_some());
        let open = opener();
        assert!(!open.get_envs().any(|(_, value)| value.is_none()));
        let mut names: Vec<_> = open.get_envs().map(|(name, _)| name.to_owned()).collect();
        names.sort();
        names.retain(|name| name != "HOME" && name != "USER");
        assert_eq!(names, ["PATH"]);
    }

    #[test]
    fn finds_the_bundle_around_a_binary() {
        let app = Path::new("/Applications/mustr.app");
        assert_eq!(bundle_of(&app.join("Contents/Helpers/mustr")), Some(app));
        assert_eq!(bundle_of(Path::new("/Users/me/bin/mustr")), None);
        assert_eq!(bundle_of(Path::new("/x/Contents/Helpers/mustr")), None);
        assert_eq!(bundle_of(Path::new("mustr")), None);
    }

    #[test]
    fn links_follow_the_app_and_spare_what_is_not_ours() {
        let tmp = tempfile::tempdir().unwrap();
        let home = tmp.path().join("home");
        let app = tmp.path().join("new/mustr.app");
        let claude = home.join(".claude");
        std::fs::create_dir_all(&claude).unwrap();
        let homes = [claude.clone(), home.join(".codex")];
        let command = home.join(".local/bin/mustr");
        let skill = claude.join("skills/mustr");
        let outcomes = || -> Vec<Outcome> {
            let done = run(&app, &home, &homes).unwrap();
            done.into_iter().map(|(_, o)| o).collect()
        };

        assert_eq!(outcomes(), [Outcome::Linked, Outcome::Linked]);
        let target = std::fs::read_link(&command).unwrap();
        assert_eq!(target, app.join("Contents/Helpers/mustr"));
        let target = std::fs::read_link(&skill).unwrap();
        assert_eq!(target, app.join("Contents/Resources/skills/mustr"));
        assert!(!home.join(".codex").exists(), "codex is not used here");
        assert_eq!(outcomes(), [Outcome::Unchanged, Outcome::Unchanged]);

        // An older copy of the app, and a link to nowhere.
        std::fs::remove_file(&command).unwrap();
        symlink(Path::new("/old/mustr.app/Contents/Helpers/mustr"), &command).unwrap();
        std::fs::remove_file(&skill).unwrap();
        symlink(Path::new("/nowhere"), &skill).unwrap();
        assert_eq!(outcomes(), [Outcome::Linked, Outcome::Linked]);

        // Someone's own command and skill.
        std::fs::remove_file(&command).unwrap();
        std::fs::write(&command, "mine").unwrap();
        std::fs::remove_file(&skill).unwrap();
        symlink(tmp.path(), &skill).unwrap();
        assert_eq!(outcomes(), [Outcome::Taken, Outcome::Taken]);
        assert_eq!(std::fs::read_to_string(&command).unwrap(), "mine");
    }
}
