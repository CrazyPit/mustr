//! What a running agent is doing right now: working, waiting for the user, or
//! finished with its turn. Agents report it themselves through hooks, so a GUI
//! can watch one small file per agent instead of scraping terminal output.

use std::path::Path;

use crate::error::{Error, Result};
use crate::store::Store;

/// Environment variable that tells hooks which state file to write.
pub const STATE_ENV: &str = "MUSTR_AGENT_STATE";

/// The last thing an agent reported.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Activity {
    /// Session is open, nothing was asked yet.
    Idle,
    /// Processing a prompt.
    Working,
    /// Blocked on the user: a permission prompt or a question.
    Waiting,
    /// Finished its turn.
    Done,
}

impl Activity {
    /// Parses a state name.
    pub fn parse(s: &str) -> Option<Activity> {
        match s {
            "idle" => Some(Activity::Idle),
            "working" => Some(Activity::Working),
            "waiting" => Some(Activity::Waiting),
            "done" => Some(Activity::Done),
            _ => None,
        }
    }

    /// State name, as stored on disk.
    pub fn as_str(self) -> &'static str {
        match self {
            Activity::Idle => "idle",
            Activity::Working => "working",
            Activity::Waiting => "waiting",
            Activity::Done => "done",
        }
    }
}

/// Records `activity` at `path`. Rewriting the same state is skipped, so a hook
/// that fires on every tool call does not wake up file watchers.
pub fn mark(path: &Path, activity: Activity) -> Result<()> {
    if read_file(path) == Some(activity) {
        return Ok(());
    }
    // The workspace may have been trashed under a live agent: never recreate it.
    let parent_exists = path.parent().is_some_and(Path::is_dir);
    if !parent_exists {
        return Err(Error::io(
            path,
            std::io::Error::from(std::io::ErrorKind::NotFound),
        ));
    }
    // Parallel tool calls fire hooks at once, so each writer needs its own temp
    // file; `atomic_write` shares one name per record.
    let tmp = path.with_extension(format!("state.{}.tmp", std::process::id()));
    std::fs::write(&tmp, activity.as_str()).map_err(|e| Error::io(&tmp, e))?;
    std::fs::rename(&tmp, path).map_err(|e| Error::io(path, e))
}

/// The agent's last reported activity, if it reports any. Only meaningful while
/// the agent is running.
pub fn read(store: &Store, project: &str, dir: &str, ws: &str, id: &str) -> Option<Activity> {
    read_file(&store.agent_state_path(project, dir, ws, id))
}

/// Forgets the reported activity (idempotent).
pub fn clear(store: &Store, project: &str, dir: &str, ws: &str, id: &str) {
    let _ = std::fs::remove_file(store.agent_state_path(project, dir, ws, id));
}

fn read_file(path: &Path) -> Option<Activity> {
    Activity::parse(std::fs::read_to_string(path).ok()?.trim())
}

/// Claude Code settings (for `--settings`) whose hooks report activity by
/// running `<mustr> agent mark <state>`. They are added to the user's own hooks,
/// not written to any settings file. `theme`, when given, overrides theirs.
pub fn claude_settings(mustr: &Path, theme: Option<&str>) -> String {
    let hook = |state: Activity| {
        let command = format!(
            "{} agent mark {}",
            shell_quote(&mustr.to_string_lossy()),
            state.as_str()
        );
        serde_json::json!([{ "type": "command", "command": command, "timeout": 5 }])
    };
    let any = |state| serde_json::json!([{ "hooks": hook(state) }]);

    let mut settings = serde_json::json!({
        "hooks": {
            "SessionStart": any(Activity::Idle),
            "UserPromptSubmit": any(Activity::Working),
            "PreToolUse": [
                { "matcher": "AskUserQuestion|ExitPlanMode", "hooks": hook(Activity::Waiting) },
            ],
            "PostToolUse": any(Activity::Working),
            "Notification": [
                { "matcher": "permission_prompt|elicitation_dialog", "hooks": hook(Activity::Waiting) },
                // Esc interrupts a turn without a Stop hook; this catches up.
                { "matcher": "idle_prompt", "hooks": hook(Activity::Done) },
            ],
            "Stop": any(Activity::Done),
        }
    });
    if let Some(theme) = theme {
        settings["theme"] = theme.into();
    }
    settings.to_string()
}

/// The theme to run Claude with in a GUI, whose colours the user picks there and
/// may change at any time: follow the terminal. A special theme (colour-blind,
/// ANSI, custom) is a deliberate choice and stays, so then this is `None`.
pub fn claude_theme(claude_home: &Path) -> Option<&'static str> {
    let theme = std::fs::read_to_string(claude_home.join("settings.json"))
        .ok()
        .and_then(|raw| serde_json::from_str::<serde_json::Value>(&raw).ok())
        .and_then(|v| v.get("theme")?.as_str().map(str::to_string));
    match theme.as_deref() {
        None | Some("dark" | "light" | "auto") => Some("auto"),
        Some(_) => None,
    }
}

/// Quotes `s` for `/bin/sh`.
fn shell_quote(s: &str) -> String {
    format!("'{}'", s.replace('\'', r"'\''"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn names_roundtrip() {
        for a in [
            Activity::Idle,
            Activity::Working,
            Activity::Waiting,
            Activity::Done,
        ] {
            assert_eq!(Activity::parse(a.as_str()), Some(a));
        }
        assert_eq!(Activity::parse("nope"), None);
    }

    #[test]
    fn mark_read_clear() {
        let tmp = tempfile::tempdir().unwrap();
        let store = Store::new(tmp.path());
        let path = store.agent_state_path("p", "main", "ws", "main");
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();

        assert_eq!(read(&store, "p", "main", "ws", "main"), None);
        mark(&path, Activity::Working).unwrap();
        assert_eq!(
            read(&store, "p", "main", "ws", "main"),
            Some(Activity::Working)
        );
        clear(&store, "p", "main", "ws", "main");
        assert_eq!(read(&store, "p", "main", "ws", "main"), None);
        clear(&store, "p", "main", "ws", "main"); // idempotent
    }

    #[test]
    fn mark_same_state_leaves_the_file_alone() {
        let tmp = tempfile::tempdir().unwrap();
        let path = tmp.path().join("main.state");
        mark(&path, Activity::Working).unwrap();
        let before = std::fs::metadata(&path).unwrap().modified().unwrap();
        std::thread::sleep(std::time::Duration::from_millis(20));
        mark(&path, Activity::Working).unwrap();
        assert_eq!(
            std::fs::metadata(&path).unwrap().modified().unwrap(),
            before
        );
    }

    #[test]
    fn mark_does_not_recreate_a_missing_workspace() {
        let tmp = tempfile::tempdir().unwrap();
        let path = tmp.path().join("gone").join("agents").join("main.state");
        assert!(mark(&path, Activity::Done).is_err());
        assert!(!tmp.path().join("gone").exists());
    }

    #[test]
    fn claude_settings_are_json_with_a_quoted_binary() {
        let raw = claude_settings(Path::new("/Apps/My App's/mustr"), None);
        let v: serde_json::Value = serde_json::from_str(&raw).unwrap();
        assert_eq!(
            v["hooks"]["Stop"][0]["hooks"][0]["command"],
            r"'/Apps/My App'\''s/mustr' agent mark done"
        );
        assert_eq!(v["hooks"]["Notification"].as_array().unwrap().len(), 2);
        assert!(v.get("theme").is_none());
        let raw = claude_settings(Path::new("/mustr"), Some("auto"));
        let v: serde_json::Value = serde_json::from_str(&raw).unwrap();
        assert_eq!(v["theme"], "auto");
    }

    #[test]
    fn claude_follows_the_terminal_unless_its_theme_is_special() {
        let home = tempfile::tempdir().unwrap();
        assert_eq!(claude_theme(home.path()), Some("auto"), "no settings");
        for (settings, expected) in [
            (r#"{}"#, Some("auto")),
            (r#"{"theme":"dark"}"#, Some("auto")),
            (r#"{"theme":"light"}"#, Some("auto")),
            (r#"{"theme":"dark-daltonized"}"#, None),
            (r#"{"theme":"custom:mine"}"#, None),
            ("not json", Some("auto")),
        ] {
            std::fs::write(home.path().join("settings.json"), settings).unwrap();
            assert_eq!(claude_theme(home.path()), expected, "{settings}");
        }
    }
}
