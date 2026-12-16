use std::path::PathBuf;

use assert_cmd::Command;
use predicates::prelude::PredicateBooleanExt;
use predicates::str::contains;
use tempfile::TempDir;

/// A `mustr` invocation rooted at a throwaway data dir. `MUSTR_ROOT` points at a
/// path *inside* the temp dir that does not exist yet, so tests can assert the
/// tool creates it. `NO_COLOR` keeps output stable for assertions.
struct Cli {
    _tmp: TempDir,
    root: PathBuf,
    /// Working directory for spawned commands — drives the cwd-derived context.
    cwd: Option<PathBuf>,
}

impl Cli {
    fn new() -> Self {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().join(".mustr");
        Cli {
            _tmp: tmp,
            root,
            cwd: None,
        }
    }

    fn cmd(&self) -> Command {
        let mut cmd = Command::cargo_bin("mustr").unwrap();
        cmd.env("MUSTR_ROOT", &self.root).env("NO_COLOR", "1");
        if let Some(cwd) = &self.cwd {
            cmd.current_dir(cwd);
        }
        cmd
    }

    /// A directory outside the data root, for use as a source.
    fn ext_dir(&self, name: &str) -> PathBuf {
        let p = self._tmp.path().join("ext").join(name);
        std::fs::create_dir_all(&p).unwrap();
        p
    }

    /// A git repo (with one commit on `branch`) outside the data root.
    fn ext_git(&self, name: &str, branch: &str) -> PathBuf {
        let p = self.ext_dir(name);
        let git = |args: &[&str]| {
            let st = std::process::Command::new("git")
                .current_dir(&p)
                .args(args)
                .status()
                .unwrap();
            assert!(st.success(), "git {args:?} failed");
        };
        git(&["init", "-q"]);
        git(&["symbolic-ref", "HEAD", &format!("refs/heads/{branch}")]);
        git(&["config", "user.email", "t@example.com"]);
        git(&["config", "user.name", "Test"]);
        std::fs::write(p.join("README"), "x").unwrap();
        git(&["add", "-A"]);
        git(&["commit", "-q", "-m", "init"]);
        p
    }
}

#[test]
fn any_command_initializes_the_data_root() {
    let cli = Cli::new();
    assert!(!cli.root.exists());

    cli.cmd().args(["project", "list"]).assert().success();

    assert!(cli.root.join("projects").is_dir());
}

#[test]
fn project_alias_p_is_equivalent() {
    let cli = Cli::new();
    cli.cmd()
        .args(["project", "add", "Fix Login"])
        .assert()
        .success();

    // The `p` alias and the `ls` alias resolve to the same commands.
    cli.cmd()
        .args(["p", "ls"])
        .assert()
        .success()
        .stdout(contains("fix-login"));
}

#[test]
fn add_reports_creation_and_list_shows_slug() {
    let cli = Cli::new();
    cli.cmd()
        .args(["project", "add", "Fix Login"])
        .assert()
        .success()
        .stdout(contains("fix-login"));

    cli.cmd()
        .args(["project", "list"])
        .assert()
        .success()
        .stdout(contains("fix-login"));
}

#[test]
fn list_marks_current_project_from_cwd() {
    let cli = with_project(); // cwd is inside `proj`
    cli.cmd()
        .args(["project", "list"])
        .assert()
        .success()
        .stdout(contains("★ proj"));
}

#[test]
fn list_empty_shows_hint() {
    let cli = Cli::new();
    cli.cmd()
        .args(["project", "list"])
        .assert()
        .success()
        .stdout(contains("mustr project add"));
}

#[test]
fn rm_with_yes_deletes_without_prompt() {
    let cli = Cli::new();
    cli.cmd()
        .args(["project", "add", "Doomed"])
        .assert()
        .success();

    cli.cmd()
        .args(["project", "rm", "doomed", "--yes"])
        .assert()
        .success();

    cli.cmd()
        .args(["project", "list"])
        .assert()
        .success()
        .stdout(contains("doomed").not());
}

#[test]
fn rm_without_yes_and_no_tty_refuses() {
    let cli = Cli::new();
    cli.cmd()
        .args(["project", "add", "Keep"])
        .assert()
        .success();

    // No TTY (assert_cmd pipes stdin) and no --yes: must refuse, not delete.
    cli.cmd()
        .args(["project", "rm", "keep"])
        .assert()
        .failure()
        .stderr(contains("--yes"));

    cli.cmd()
        .args(["project", "list"])
        .assert()
        .success()
        .stdout(contains("keep"));
}

#[test]
fn rm_unknown_slug_fails() {
    let cli = Cli::new();
    cli.cmd()
        .args(["project", "rm", "ghost", "--yes"])
        .assert()
        .failure()
        .stderr(contains("not found"));
}

#[test]
fn add_duplicate_fails() {
    let cli = Cli::new();
    cli.cmd()
        .args(["project", "add", "Fix Login"])
        .assert()
        .success();
    cli.cmd()
        .args(["project", "add", "Fix Login"])
        .assert()
        .failure()
        .stderr(contains("already exists"));
}

#[test]
fn add_invalid_name_fails() {
    let cli = Cli::new();
    cli.cmd()
        .args(["project", "add", "!!!"])
        .assert()
        .failure()
        .stderr(contains("valid"));
}

#[test]
fn rename_changes_slug() {
    let cli = Cli::new();
    cli.cmd()
        .args(["project", "add", "Fix Login"])
        .assert()
        .success();

    cli.cmd()
        .args(["project", "rename", "fix-login", "Login Fixes"])
        .assert()
        .success();

    cli.cmd()
        .args(["project", "list"])
        .assert()
        .success()
        .stdout(contains("login-fixes").and(contains("fix-login").not()));
}

#[test]
fn dir_list_shows_reserved_folders() {
    let cli = with_project();

    cli.cmd()
        .args(["dir", "list"])
        .assert()
        .success()
        .stdout(contains("main").and(contains("pinned")));
}

#[test]
fn dir_add_then_list() {
    let cli = with_project();

    cli.cmd().args(["dir", "add", "Notes"]).assert().success();

    cli.cmd()
        .args(["d", "ls"])
        .assert()
        .success()
        .stdout(contains("notes"));
}

#[test]
fn dir_rm_reserved_fails() {
    let cli = with_project();

    cli.cmd()
        .args(["dir", "rm", "main", "--yes"])
        .assert()
        .failure()
        .stderr(contains("reserved"));
}

#[test]
fn dir_rm_with_yes_deletes() {
    let cli = with_project();
    cli.cmd().args(["dir", "add", "scratch"]).assert().success();

    cli.cmd()
        .args(["dir", "rm", "scratch", "--yes"])
        .assert()
        .success();

    cli.cmd()
        .args(["dir", "list"])
        .assert()
        .success()
        .stdout(contains("scratch").not());
}

#[test]
fn dir_rename_changes_slug() {
    let cli = with_project();
    cli.cmd().args(["dir", "add", "abc"]).assert().success();

    cli.cmd()
        .args(["dir", "rename", "abc", "Super Subproject"])
        .assert()
        .success();

    cli.cmd()
        .args(["dir", "list"])
        .assert()
        .success()
        .stdout(contains("super-subproject").and(contains("abc").not()));
}

#[test]
fn dir_project_flag_targets_another_project() {
    let cli = Cli::new();
    cli.cmd()
        .args(["project", "add", "alpha"])
        .assert()
        .success(); // default
    cli.cmd()
        .args(["project", "add", "beta"])
        .assert()
        .success();

    // Add to beta via the flag, placed after the subcommand.
    cli.cmd()
        .args(["dir", "add", "extradir", "-p", "beta"])
        .assert()
        .success();

    cli.cmd()
        .args(["dir", "ls", "--project", "beta"])
        .assert()
        .success()
        .stdout(contains("extradir"));

    // The other project (alpha) does not have it.
    cli.cmd()
        .args(["dir", "ls", "-p", "alpha"])
        .assert()
        .success()
        .stdout(contains("extradir").not());
}

#[test]
fn project_mv_alias_renames() {
    let cli = Cli::new();
    cli.cmd().args(["project", "add", "old"]).assert().success();

    cli.cmd().args(["p", "mv", "old", "new"]).assert().success();

    // Match the row (indented slug), not the whole output: the header echoes
    // the store path, and macOS tmp dirs live under /var/folders — which
    // contains the substring "old".
    cli.cmd()
        .args(["project", "list"])
        .assert()
        .success()
        .stdout(contains("\n    new").and(contains("\n    old").not()));
}

#[test]
fn dir_mv_alias_renames() {
    let cli = with_project();
    cli.cmd().args(["dir", "add", "old"]).assert().success();

    cli.cmd().args(["d", "mv", "old", "new"]).assert().success();

    cli.cmd()
        .args(["dir", "list"])
        .assert()
        .success()
        .stdout(contains("new").and(contains("old").not()));
}

#[test]
fn dir_without_any_project_fails() {
    let cli = Cli::new();
    cli.cmd()
        .args(["dir", "list"])
        .assert()
        .failure()
        .stderr(contains("project"));
}

/// Creates a project `proj` and runs later commands from inside it, so the
/// cwd-derived context resolves the project without an explicit `--project`.
fn with_project() -> Cli {
    let mut cli = Cli::new();
    cli.cmd()
        .args(["project", "add", "proj"])
        .assert()
        .success();
    cli.cwd = Some(cli.root.join("projects").join("proj"));
    cli
}

#[test]
fn project_single_limits_it_to_one_workspace() {
    let cli = with_project();
    let run = |args: &[&str]| cli.cmd().args(args).assert();
    run(&["project", "single"])
        .failure()
        .stderr(contains("exactly one"));
    run(&["w", "add", "only"]).success();
    run(&["project", "list"])
        .success()
        .stdout(contains("single workspace").not());

    run(&["project", "single"]).success();
    run(&["project", "list"])
        .success()
        .stdout(contains("single workspace"));
    run(&["w", "add", "more"])
        .failure()
        .stderr(contains("limited to a single workspace"));

    run(&["project", "single", "proj", "--off"]).success();
    run(&["w", "add", "more"]).success();
    run(&["project", "single", "proj"])
        .failure()
        .stderr(contains("has 2 workspaces"));
    run(&["project", "single", "ghost"])
        .failure()
        .stderr(contains("not found"));
}

#[test]
fn ws_add_lists_with_description_and_prefix() {
    let cli = with_project();
    cli.cmd()
        .args(["w", "add", "tb-123", "-d", "Fix bug"])
        .assert()
        .success();

    // Single dir: no prefix.
    cli.cmd()
        .args(["w", "ls", "main"])
        .assert()
        .success()
        .stdout(
            contains("tb-123")
                .and(contains("Fix bug"))
                .and(contains("main/tb-123").not()),
        );

    // All dirs: prefixed.
    cli.cmd()
        .args(["w", "ls"])
        .assert()
        .success()
        .stdout(contains("main/tb-123"));
}

#[test]
fn ws_rm_soft_moves_to_trash() {
    let cli = with_project();
    cli.cmd().args(["w", "add", "x"]).assert().success();

    cli.cmd().args(["w", "rm", "x"]).assert().success();

    cli.cmd()
        .args(["w", "ls", "trash"])
        .assert()
        .success()
        .stdout(contains("x"));
    cli.cmd()
        .args(["w", "ls", "main"])
        .assert()
        .success()
        .stdout(contains("x").not());
}

#[test]
fn ws_rm_bare_removes_cwd_workspace() {
    let mut cli = with_project();
    cli.cmd().args(["w", "add", "cur"]).assert().success();
    cli.cwd = Some(
        cli.root
            .join("projects")
            .join("proj")
            .join("main")
            .join("cur"),
    );

    cli.cmd()
        .args(["w", "rm"])
        .assert()
        .success()
        .stdout(contains("trash"));

    // The cwd itself was just trashed — run the assertions from the project root.
    cli.cwd = Some(cli.root.join("projects").join("proj"));
    cli.cmd()
        .args(["w", "ls", "trash"])
        .assert()
        .success()
        .stdout(contains("cur"));
    cli.cmd()
        .args(["w", "ls", "main"])
        .assert()
        .success()
        .stdout(contains("cur").not());
}

#[test]
fn ws_rm_bare_outside_workspace_fails() {
    // cwd is the project root — a project, but not a workspace.
    let cli = with_project();
    cli.cmd()
        .args(["w", "rm"])
        .assert()
        .failure()
        .stderr(contains("not inside a workspace"));
}

#[test]
fn ws_rm_trash_permanent_with_yes() {
    let cli = with_project();
    cli.cmd().args(["w", "add", "x"]).assert().success();
    cli.cmd().args(["w", "rm", "x"]).assert().success(); // -> trash/x

    cli.cmd()
        .args(["w", "rm", "trash/x", "--yes"])
        .assert()
        .success();
    cli.cmd()
        .args(["w", "ls", "trash"])
        .assert()
        .success()
        .stdout(contains("no matching").or(contains("x").not()));
}

#[test]
fn ws_rm_permanent_without_confirm_refuses() {
    let cli = with_project();
    cli.cmd().args(["w", "add", "y"]).assert().success();

    // --permanent needs confirmation; no TTY and no --force/--yes -> refuse.
    cli.cmd()
        .args(["w", "rm", "y", "--permanent"])
        .assert()
        .failure()
        .stderr(contains("--yes"));
}

#[test]
fn ws_rm_auto_suffix_is_reported() {
    let cli = with_project();
    cli.cmd().args(["w", "add", "dup"]).assert().success();
    cli.cmd().args(["w", "rm", "dup"]).assert().success(); // trash/dup
    cli.cmd().args(["w", "add", "dup"]).assert().success();

    cli.cmd()
        .args(["w", "rm", "dup"])
        .assert()
        .success()
        .stdout(contains("dup-2").and(contains("name was taken")));
}

#[test]
fn ws_mv_between_dirs() {
    let cli = with_project();
    cli.cmd().args(["w", "add", "z"]).assert().success();

    cli.cmd()
        .args(["w", "mv", "z", "pinned"])
        .assert()
        .success();

    cli.cmd()
        .args(["w", "ls", "pinned"])
        .assert()
        .success()
        .stdout(contains("z"));
}

#[test]
fn ws_rename_slug_and_description() {
    let cli = with_project();
    cli.cmd()
        .args(["w", "add", "a", "-d", "old"])
        .assert()
        .success();

    cli.cmd().args(["w", "rename", "a", "b"]).assert().success();
    cli.cmd()
        .args(["w", "rename", "b", "-d", "new desc"])
        .assert()
        .success();

    cli.cmd()
        .args(["w", "ls", "main"])
        .assert()
        .success()
        .stdout(
            contains("b")
                .and(contains("new desc"))
                .and(contains("\na ").not()),
        );
}

#[test]
fn ws_grep_finds_by_description_with_prefix() {
    let cli = with_project();
    cli.cmd()
        .args(["w", "add", "login", "-d", "Fix incognito mode"])
        .assert()
        .success();

    cli.cmd()
        .args(["w", "grep", "INCOG"])
        .assert()
        .success()
        .stdout(contains("main/login"));
}

#[test]
fn ws_purge_empties_trash() {
    let cli = with_project();
    cli.cmd().args(["w", "add", "p1"]).assert().success();
    cli.cmd().args(["w", "rm", "p1"]).assert().success(); // -> trash

    cli.cmd().args(["w", "purge", "--yes"]).assert().success();

    cli.cmd()
        .args(["w", "ls", "trash"])
        .assert()
        .success()
        .stdout(contains("p1").not());
}

#[test]
fn path_prints_workspace_directory() {
    let cli = with_project();
    cli.cmd().args(["w", "add", "tb-123"]).assert().success();

    let expected = cli
        .root
        .join("projects")
        .join("proj")
        .join("main")
        .join("tb-123");
    cli.cmd()
        .args(["path", "tb-123"])
        .assert()
        .success()
        .stdout(contains(expected.to_str().unwrap()));

    cli.cmd()
        .args(["path", "ghost"])
        .assert()
        .failure()
        .stderr(contains("not found"));
}

#[test]
fn ws_ls_hides_trash_unless_all_or_trash_flag() {
    let cli = with_project();
    cli.cmd().args(["w", "add", "x"]).assert().success();
    cli.cmd().args(["w", "rm", "x"]).assert().success(); // -> trash/x

    // Default all-dirs listing excludes trash.
    cli.cmd()
        .args(["w", "ls"])
        .assert()
        .success()
        .stdout(contains("trash/x").not());

    // --all and --trash both reveal it.
    cli.cmd()
        .args(["w", "ls", "--all"])
        .assert()
        .success()
        .stdout(contains("trash/x"));
    cli.cmd()
        .args(["w", "ls", "--trash"])
        .assert()
        .success()
        .stdout(contains("trash/x"));
}

#[test]
fn source_add_then_list() {
    let cli = with_project();
    let dir = cli.ext_dir("mylib");

    cli.cmd()
        .args(["src", "add", dir.to_str().unwrap(), "lib"])
        .assert()
        .success();

    cli.cmd()
        .args(["source", "ls"])
        .assert()
        .success()
        .stdout(contains("lib"));
}

#[test]
fn source_ls_marks_git_repos() {
    let cli = with_project();
    let repo = cli.ext_git("backend", "main");

    cli.cmd()
        .args(["src", "add", repo.to_str().unwrap()])
        .assert()
        .success();

    cli.cmd()
        .args(["src", "ls"])
        .assert()
        .success()
        .stdout(contains("backend").and(contains("(git)")));
}

#[test]
fn source_rm_removes_entry() {
    let cli = with_project();
    let dir = cli.ext_dir("mylib");
    cli.cmd()
        .args(["src", "add", dir.to_str().unwrap(), "lib"])
        .assert()
        .success();

    cli.cmd().args(["src", "rm", "lib"]).assert().success();

    cli.cmd()
        .args(["src", "ls"])
        .assert()
        .success()
        .stdout(contains("lib").not());
}

#[test]
fn source_mv_renames() {
    let cli = with_project();
    let dir = cli.ext_dir("mylib");
    cli.cmd()
        .args(["src", "add", dir.to_str().unwrap(), "a"])
        .assert()
        .success();

    cli.cmd().args(["src", "mv", "a", "b"]).assert().success();

    cli.cmd()
        .args(["src", "ls"])
        .assert()
        .success()
        .stdout(contains("b").and(contains("\n  a ").not()));
}

#[test]
fn source_rm_unknown_fails() {
    let cli = with_project();
    cli.cmd()
        .args(["src", "rm", "ghost"])
        .assert()
        .failure()
        .stderr(contains("not found"));
}

#[test]
fn ws_src_add_worktree_creates_worktree_and_lists() {
    let cli = with_project();
    let repo = cli.ext_git("backend", "main");
    cli.cmd()
        .args(["src", "add", repo.to_str().unwrap(), "backend"])
        .assert()
        .success();
    cli.cmd().args(["w", "add", "tb-1"]).assert().success();

    cli.cmd()
        .args(["w", "src", "add-worktree", "backend", "-w", "tb-1"])
        .assert()
        .success();

    cli.cmd()
        .args(["w", "src", "ls", "-w", "tb-1"])
        .assert()
        .success()
        .stdout(
            contains("backend")
                .and(contains("worktree"))
                .and(contains("tb-1")),
        );
}

#[test]
fn ws_src_add_links_by_default() {
    let cli = with_project();
    let lib = cli.ext_dir("lib");
    cli.cmd()
        .args(["src", "add", lib.to_str().unwrap(), "lib"])
        .assert()
        .success();
    cli.cmd().args(["w", "add", "tb-1"]).assert().success();

    cli.cmd()
        .args(["w", "src", "add", "lib", "-w", "tb-1"])
        .assert()
        .success();
    cli.cmd()
        .args(["w", "src", "ls", "-w", "tb-1"])
        .assert()
        .success()
        .stdout(contains("lib").and(contains("link")));
}

#[test]
fn ws_src_add_worktree_from_adhoc_path() {
    // A repo that is NOT registered as a project source — pass its path directly.
    let cli = with_project();
    let repo = cli.ext_git("vendor", "main");
    cli.cmd().args(["w", "add", "tb-1"]).assert().success();

    cli.cmd()
        .args([
            "w",
            "src",
            "add-worktree",
            repo.to_str().unwrap(),
            "-w",
            "tb-1",
        ])
        .assert()
        .success();
    cli.cmd()
        .args(["w", "src", "ls", "-w", "tb-1"])
        .assert()
        .success()
        .stdout(contains("vendor").and(contains("worktree")));
}

#[test]
fn ws_src_create_worktree_converts_symlink() {
    let cli = with_project();
    let repo = cli.ext_git("backend", "main");
    cli.cmd()
        .args(["src", "add", repo.to_str().unwrap(), "backend"])
        .assert()
        .success();
    cli.cmd().args(["w", "add", "tb-1"]).assert().success();
    cli.cmd()
        .args(["w", "src", "add", "backend", "-w", "tb-1"])
        .assert()
        .success();

    cli.cmd()
        .args(["w", "src", "create-worktree", "backend", "-w", "tb-1"])
        .assert()
        .success()
        .stderr(contains("worktree"));
    cli.cmd()
        .args(["w", "src", "ls", "-w", "tb-1"])
        .assert()
        .success()
        .stdout(contains("backend").and(contains("worktree")));
}

#[test]
fn ws_src_add_all_and_rm() {
    let cli = with_project();
    let repo = cli.ext_git("backend", "main");
    let lib = cli.ext_dir("lib");
    cli.cmd()
        .args(["src", "add", repo.to_str().unwrap(), "backend"])
        .assert()
        .success();
    cli.cmd()
        .args(["src", "add", lib.to_str().unwrap(), "lib"])
        .assert()
        .success();
    cli.cmd().args(["w", "add", "tb-1"]).assert().success();

    cli.cmd()
        .args(["w", "src", "add", "--all", "-w", "tb-1"])
        .assert()
        .success();
    cli.cmd()
        .args(["w", "src", "ls", "-w", "tb-1"])
        .assert()
        .success()
        .stdout(contains("backend").and(contains("lib")));

    cli.cmd()
        .args(["w", "src", "rm", "lib", "-w", "tb-1", "-f"])
        .assert()
        .success();
    cli.cmd()
        .args(["w", "src", "ls", "-w", "tb-1"])
        .assert()
        .success()
        .stdout(contains("lib").not());
}

#[test]
fn ws_src_infers_workspace_from_cwd() {
    let mut cli = with_project();
    let lib = cli.ext_dir("lib");
    cli.cmd()
        .args(["src", "add", lib.to_str().unwrap(), "lib"])
        .assert()
        .success();
    cli.cmd().args(["w", "add", "tb-1"]).assert().success();

    // cd into the workspace; no -w needed.
    cli.cwd = Some(
        cli.root
            .join("projects")
            .join("proj")
            .join("main")
            .join("tb-1"),
    );
    cli.cmd()
        .args(["w", "src", "add", "lib"])
        .assert()
        .success();
    cli.cmd()
        .args(["w", "src", "ls"])
        .assert()
        .success()
        .stdout(contains("lib").and(contains("link")));
}

#[test]
fn agent_open_unknown_kind_fails() {
    let mut cli = with_project();
    cli.cmd().args(["w", "add", "tb-1"]).assert().success();
    cli.cwd = Some(
        cli.root
            .join("projects")
            .join("proj")
            .join("main")
            .join("tb-1"),
    );

    cli.cmd()
        .args(["agent", "open", "--type", "opencode"])
        .assert()
        .failure()
        .stderr(contains("unknown agent"));
}

#[test]
fn agent_open_without_workspace_fails() {
    let cli = with_project(); // cwd is the project, not a workspace
    cli.cmd()
        .args(["agent", "open"])
        .assert()
        .failure()
        .stderr(contains("workspace"));
}

#[test]
fn agent_open_alerts_when_already_running() {
    let mut cli = with_project();
    cli.cmd().args(["w", "add", "tb-1"]).assert().success();
    let ws_dir = cli
        .root
        .join("projects")
        .join("proj")
        .join("main")
        .join("tb-1");
    cli.cwd = Some(ws_dir.clone());

    write_agent(&ws_dir, "main", "test-sid");
    // A live pid lock means the agent is running.
    std::fs::write(
        ws_dir.join("agents").join("main.lock"),
        std::process::id().to_string(),
    )
    .unwrap();

    cli.cmd()
        .args(["agent", "open"])
        .assert()
        .failure()
        .stderr(contains("already running"));
}

#[test]
fn unknown_project_flag_reports_project_not_found() {
    let cli = with_project();
    // Wrong --project should blame the project, not something deeper.
    cli.cmd()
        .args(["agent", "open", "-p", "ghost", "-w", "x"])
        .assert()
        .failure()
        .stderr(contains("project 'ghost' not found"));
}

/// Writes a fake agent record so agent ls/rm/rename tests need no real launch.
fn write_agent(ws_dir: &std::path::Path, slug: &str, session_id: &str) {
    std::fs::write(
        ws_dir.join("agents").join(format!("{slug}.toml")),
        format!("id = \"aid\"\nkind = \"claude\"\nsession_id = \"{session_id}\"\ncreated_at = \"2026-06-03T00:00:00Z\"\n"),
    )
    .unwrap();
}

#[test]
fn agent_ls_shows_records_with_status() {
    let mut cli = with_project();
    cli.cmd().args(["w", "add", "tb-1"]).assert().success();
    let ws = cli
        .root
        .join("projects")
        .join("proj")
        .join("main")
        .join("tb-1");
    cli.cwd = Some(ws.clone());
    write_agent(&ws, "main", "sid-1");

    cli.cmd().args(["agent", "ls"]).assert().success().stdout(
        contains("main")
            .and(contains("claude"))
            .and(contains("idle")),
    );
}

#[test]
fn agent_ls_bare_project_flag_uses_cwd_project() {
    let mut cli = with_project();
    cli.cmd().args(["w", "add", "tb-1"]).assert().success();
    let ws = cli
        .root
        .join("projects")
        .join("proj")
        .join("main")
        .join("tb-1");
    cli.cwd = Some(ws.clone());
    write_agent(&ws, "main", "sid-1");

    // `-p` with no value is not an error — it means "the cwd project".
    cli.cmd()
        .args(["agent", "ls", "-p"])
        .assert()
        .success()
        .stdout(contains("agents · proj").and(contains("main/tb-1/main")));
}

#[test]
fn agent_ls_scopes_to_cwd_workspace_unless_p() {
    let mut cli = with_project();
    cli.cmd().args(["w", "add", "tb-1"]).assert().success();
    cli.cmd().args(["w", "add", "tb-2"]).assert().success();
    let base = cli.root.join("projects").join("proj").join("main");
    write_agent(&base.join("tb-1"), "alpha", "s1");
    write_agent(&base.join("tb-2"), "beta", "s2");
    cli.cwd = Some(base.join("tb-1"));

    // Inside a workspace, plain `a ls` is scoped to it.
    cli.cmd()
        .args(["agent", "ls"])
        .assert()
        .success()
        .stdout(contains("alpha").and(contains("beta").not()));

    // `-p` widens to the whole project.
    cli.cmd()
        .args(["agent", "ls", "-p"])
        .assert()
        .success()
        .stdout(contains("alpha").and(contains("beta")));
}

#[test]
fn agent_rename_then_rm() {
    let mut cli = with_project();
    cli.cmd().args(["w", "add", "tb-1"]).assert().success();
    let ws = cli
        .root
        .join("projects")
        .join("proj")
        .join("main")
        .join("tb-1");
    cli.cwd = Some(ws.clone());
    write_agent(&ws, "main", "sid-1");

    cli.cmd()
        .args(["agent", "mv", "main", "review"])
        .assert()
        .success();
    cli.cmd()
        .args(["agent", "ls"])
        .assert()
        .success()
        .stdout(contains("review"));

    cli.cmd()
        .args(["agent", "rm", "review", "-f"])
        .assert()
        .success();
    cli.cmd()
        .args(["agent", "ls"])
        .assert()
        .success()
        .stdout(contains("no agents"));
}

#[test]
fn agent_rm_unknown_fails() {
    let mut cli = with_project();
    cli.cmd().args(["w", "add", "tb-1"]).assert().success();
    cli.cwd = Some(
        cli.root
            .join("projects")
            .join("proj")
            .join("main")
            .join("tb-1"),
    );
    cli.cmd()
        .args(["agent", "rm", "ghost", "-f"])
        .assert()
        .failure()
        .stderr(contains("agent 'ghost' not found"));
}

#[test]
fn agent_list_active_filters_running() {
    let mut cli = with_project();
    cli.cmd().args(["w", "add", "tb-1"]).assert().success();
    let ws = cli
        .root
        .join("projects")
        .join("proj")
        .join("main")
        .join("tb-1");
    cli.cwd = Some(ws.clone());
    write_agent(&ws, "main", "s1");
    write_agent(&ws, "second", "s2");
    // Mark `main` running with a live pid (this test process).
    std::fs::write(
        ws.join("agents").join("main.lock"),
        std::process::id().to_string(),
    )
    .unwrap();

    cli.cmd()
        .args(["agent", "ls", "--active"])
        .assert()
        .success()
        .stdout(contains("main/tb-1/main").and(contains("second").not()));

    cli.cmd()
        .args(["agent", "ls"])
        .assert()
        .success()
        .stdout(contains("main/tb-1/main").and(contains("main/tb-1/second")));
}

#[test]
fn agent_close_terminates_running_process() {
    let mut cli = with_project();
    cli.cmd().args(["w", "add", "tb-1"]).assert().success();
    let ws = cli
        .root
        .join("projects")
        .join("proj")
        .join("main")
        .join("tb-1");
    cli.cwd = Some(ws.clone());
    write_agent(&ws, "main", "sid");

    // A real process to stand in for the agent.
    let mut child = std::process::Command::new("sleep")
        .arg("5")
        .spawn()
        .unwrap();
    std::fs::write(ws.join("agents").join("main.lock"), child.id().to_string()).unwrap();

    cli.cmd()
        .args(["agent", "close", "main"])
        .assert()
        .success()
        .stdout(contains("Closed agent main"));

    // The process was signalled (wait reaps it) and the lock is cleared.
    child.wait().unwrap();
    assert!(!ws.join("agents").join("main.lock").exists());
}

#[test]
fn agent_close_by_full_path_from_outside_workspace() {
    let mut cli = with_project();
    cli.cmd().args(["w", "add", "tb-1"]).assert().success();
    let ws = cli
        .root
        .join("projects")
        .join("proj")
        .join("main")
        .join("tb-1");
    write_agent(&ws, "main", "sid");

    let mut child = std::process::Command::new("sleep")
        .arg("5")
        .spawn()
        .unwrap();
    std::fs::write(ws.join("agents").join("main.lock"), child.id().to_string()).unwrap();

    // cwd is outside any workspace; the dir/ws/slug address (as `a ls` prints it)
    // plus -p is enough to locate the agent.
    cli.cwd = Some(cli.root.clone());
    cli.cmd()
        .args(["agent", "close", "main/tb-1/main", "-p", "proj"])
        .assert()
        .success()
        .stdout(contains("Closed agent main"));

    child.wait().unwrap();
    assert!(!ws.join("agents").join("main.lock").exists());
}

#[test]
fn agent_close_when_not_running_reports_so() {
    let mut cli = with_project();
    cli.cmd().args(["w", "add", "tb-1"]).assert().success();
    let ws = cli
        .root
        .join("projects")
        .join("proj")
        .join("main")
        .join("tb-1");
    cli.cwd = Some(ws.clone());
    write_agent(&ws, "main", "sid");

    cli.cmd()
        .args(["agent", "close", "main"])
        .assert()
        .success()
        .stdout(contains("not running"));
}

#[test]
fn config_set_get_list_unset() {
    let cli = Cli::new();

    // Set then get.
    cli.cmd()
        .args(["config", "default_agent", "codex"])
        .assert()
        .success()
        .stdout(contains("Set default_agent = codex"));
    cli.cmd()
        .args(["config", "default_agent"])
        .assert()
        .success()
        .stdout(contains("codex"));

    // List shows every key with its current value.
    cli.cmd()
        .args(["config"])
        .assert()
        .success()
        .stdout(contains("default_agent = codex"));

    // Unset reverts to default.
    cli.cmd()
        .args(["config", "default_agent", "--unset"])
        .assert()
        .success();
    cli.cmd()
        .args(["config", "default_agent"])
        .assert()
        .success()
        .stdout(contains("unset"));
}

#[test]
fn config_rejects_invalid_value_and_unknown_key() {
    let cli = Cli::new();
    cli.cmd()
        .args(["config", "default_agent", "opencode"])
        .assert()
        .failure()
        .stderr(contains("invalid value"));
    cli.cmd()
        .args(["config", "ghost", "x"])
        .assert()
        .failure()
        .stderr(contains("unknown config key"));
}

#[test]
fn status_workspace_shows_sections() {
    let mut cli = with_project();
    cli.cmd()
        .args(["w", "add", "tb-1", "-d", "Fix it"])
        .assert()
        .success();
    let ws = cli
        .root
        .join("projects")
        .join("proj")
        .join("main")
        .join("tb-1");
    write_agent(&ws, "main", "sid");
    std::fs::write(ws.join("docs").join("plan.md"), "x").unwrap();
    cli.cwd = Some(ws);

    // Bare `mustr` (no command) renders the workspace overview.
    cli.cmd().assert().success().stdout(
        contains("proj / main / tb-1")
            .and(contains("Fix it"))
            .and(contains("artifacts"))
            .and(contains("plan.md")),
    );
}

#[test]
fn status_global_lists_projects_with_totals() {
    let cli = Cli::new(); // cwd outside the data root -> global context
    cli.cmd()
        .args(["project", "add", "alpha"])
        .assert()
        .success();
    cli.cmd()
        .args(["status"])
        .assert()
        .success()
        .stdout(contains("alpha").and(contains("totals")));
}

#[test]
fn project_default_resolves_outside_any_project() {
    let cli = Cli::new(); // cwd outside the data root -> no cwd project
    cli.cmd()
        .args(["project", "add", "webapp"])
        .assert()
        .success();
    cli.cmd()
        .args(["project", "default", "webapp"])
        .assert()
        .success()
        .stdout(contains("Default project set to webapp"));

    // A project-scoped command now falls back to the default.
    cli.cmd()
        .args(["dir", "ls"])
        .assert()
        .success()
        .stdout(contains("dirs · webapp"));
}

#[test]
fn project_default_shows_and_clears() {
    let cli = Cli::new();
    cli.cmd()
        .args(["project", "add", "webapp"])
        .assert()
        .success();

    cli.cmd()
        .args(["project", "default"])
        .assert()
        .success()
        .stdout(contains("no default project set"));

    cli.cmd()
        .args(["project", "default", "webapp"])
        .assert()
        .success();
    cli.cmd()
        .args(["project", "default"])
        .assert()
        .success()
        .stdout(contains("webapp"));

    cli.cmd()
        .args(["project", "default", "--unset"])
        .assert()
        .success();
    cli.cmd()
        .args(["project", "default"])
        .assert()
        .success()
        .stdout(contains("no default project set"));
}

#[test]
fn project_default_unknown_errors() {
    let cli = Cli::new();
    cli.cmd()
        .args(["project", "default", "ghost"])
        .assert()
        .failure()
        .stderr(contains("not found"));
}

#[test]
fn cwd_project_beats_default() {
    let mut cli = Cli::new();
    cli.cmd()
        .args(["project", "add", "alpha"])
        .assert()
        .success();
    cli.cmd()
        .args(["project", "add", "beta"])
        .assert()
        .success();
    cli.cmd()
        .args(["project", "default", "alpha"])
        .assert()
        .success();

    // Inside beta, the cwd wins over the default (alpha).
    cli.cwd = Some(cli.root.join("projects").join("beta"));
    cli.cmd()
        .args(["dir", "ls"])
        .assert()
        .success()
        .stdout(contains("dirs · beta"));
}

#[test]
fn no_default_outside_project_errors() {
    let cli = Cli::new();
    cli.cmd()
        .args(["project", "add", "webapp"])
        .assert()
        .success();
    cli.cmd()
        .args(["dir", "ls"])
        .assert()
        .failure()
        .stderr(contains("not inside a project"));
}

#[test]
fn workspace_add_prints_path_to_stdout_message_to_stderr() {
    let cli = with_project();
    let expected = cli
        .root
        .join("projects")
        .join("proj")
        .join("main")
        .join("tb-1");

    let out = cli
        .cmd()
        .args(["w", "add", "tb-1"])
        .assert()
        .success()
        // The descriptive message goes to stderr so stdout stays cd-able.
        .stderr(contains("Created workspace"))
        .get_output()
        .stdout
        .clone();
    let printed = String::from_utf8(out).unwrap();
    assert_eq!(printed.trim(), expected.to_str().unwrap());
}

#[test]
fn workspace_path_subcommand_prints_full_path() {
    let cli = with_project();
    cli.cmd().args(["w", "add", "tb-1"]).assert().success();
    let expected = cli
        .root
        .join("projects")
        .join("proj")
        .join("main")
        .join("tb-1");

    cli.cmd()
        .args(["w", "path", "tb-1"])
        .assert()
        .success()
        .stdout(contains(expected.to_str().unwrap()));
}

#[test]
fn add_alias_a_creates_workspace() {
    let cli = with_project();
    // `w a` is the `a` alias for `w add`.
    cli.cmd().args(["w", "a", "tb-9"]).assert().success();
    cli.cmd()
        .args(["w", "ls"])
        .assert()
        .success()
        .stdout(contains("tb-9"));
}

/// Puts a stand-in `claude` first on PATH. It records its arguments, then runs
/// `body`, so launches can be tested without the real CLI.
#[cfg(unix)]
fn fake_claude(cli: &Cli, body: &str) -> (std::ffi::OsString, PathBuf) {
    use std::os::unix::fs::PermissionsExt;
    let bin = cli._tmp.path().join("bin");
    std::fs::create_dir_all(&bin).unwrap();
    let args = cli._tmp.path().join("args");
    let script = format!(
        "#!/bin/sh\nprintf '%s\\n' \"$@\" > '{}'\n{body}\n",
        args.display()
    );
    let exe = bin.join("claude");
    std::fs::write(&exe, script).unwrap();
    std::fs::set_permissions(&exe, std::fs::Permissions::from_mode(0o755)).unwrap();
    let mut path = bin.into_os_string();
    path.push(":");
    path.push(std::env::var_os("PATH").unwrap());
    (path, args)
}

#[test]
#[cfg(unix)]
fn agent_open_track_installs_hooks_and_cleans_up() {
    let cli = with_project();
    cli.cmd().args(["w", "add", "tb-1"]).assert().success();
    let agents = cli.root.join("projects/proj/main/tb-1/agents");
    let seen = cli._tmp.path().join("seen");
    let (path, args) = fake_claude(
        &cli,
        &format!(
            "echo \"$MUSTR_AGENT_STATE\" > '{}'; echo working > \"$MUSTR_AGENT_STATE\"",
            seen.display()
        ),
    );

    cli.cmd()
        .env("PATH", path)
        .args(["agent", "open", "-p", "proj", "-w", "tb-1"])
        .args(["--track", "--prompt", "do it"])
        .assert()
        .success();

    let args = std::fs::read_to_string(args).unwrap();
    let args: Vec<&str> = args.lines().collect();
    assert_eq!(args[0], "--settings");
    assert!(args[1].contains("agent mark done"), "{}", args[1]);
    assert_eq!(args.last(), Some(&"do it"), "the prompt stays positional");
    let state = std::fs::read_to_string(seen).unwrap();
    let state = std::path::Path::new(state.trim());
    assert_eq!(state.parent().unwrap(), agents);
    assert!(!state.exists(), "cleared on exit");
    assert!(!agents.join("main.lock").exists(), "cleared on exit");
}

#[test]
#[cfg(unix)]
fn agent_renamed_while_it_runs_is_cleaned_up_under_its_new_name() {
    let cli = with_project();
    cli.cmd().args(["w", "add", "tb-1"]).assert().success();
    let agents = cli.root.join("projects/proj/main/tb-1/agents");
    let (path, _) = fake_claude(
        &cli,
        &format!(
            "'{}' agent rename -p proj -w tb-1 main review && test -f '{}'",
            env!("CARGO_BIN_EXE_mustr"),
            agents.join("review.lock").display()
        ),
    );
    cli.cmd()
        .env("PATH", path)
        .args(["agent", "open", "-p", "proj", "-w", "tb-1", "--track"])
        .assert()
        .success();

    let left: Vec<_> = std::fs::read_dir(&agents)
        .unwrap()
        .map(|e| e.unwrap().file_name().into_string().unwrap())
        .collect();
    assert_eq!(left, ["review.toml"]);
}

#[test]
#[cfg(unix)]
fn agent_open_without_track_passes_no_settings() {
    let cli = with_project();
    cli.cmd().args(["w", "add", "tb-1"]).assert().success();
    let (path, args) = fake_claude(&cli, "");
    cli.cmd()
        .env("PATH", path)
        .args(["agent", "open", "-p", "proj", "-w", "tb-1"])
        .assert()
        .success();
    assert!(
        !std::fs::read_to_string(args)
            .unwrap()
            .contains("--settings")
    );
}

#[test]
fn agent_mark_writes_state_only_for_a_tracked_agent() {
    let cli = Cli::new();
    let state = cli._tmp.path().join("main.state");

    cli.cmd()
        .env_remove("MUSTR_AGENT_STATE")
        .args(["agent", "mark", "done"])
        .assert()
        .success()
        .stdout("");
    assert!(!cli.root.exists(), "marking needs no store");

    cli.cmd()
        .env("MUSTR_AGENT_STATE", &state)
        .args(["agent", "mark", "waiting"])
        .assert()
        .success()
        .stdout("");
    assert_eq!(std::fs::read_to_string(&state).unwrap(), "waiting");

    cli.cmd()
        .env("MUSTR_AGENT_STATE", &state)
        .args(["agent", "mark", "bogus"])
        .assert()
        .failure()
        .stderr(contains("unknown agent activity"));
}

#[test]
#[cfg(unix)]
fn agent_open_says_how_to_install_a_missing_agent() {
    let cli = with_project();
    cli.cmd().args(["w", "add", "tb-1"]).assert().success();
    cli.cmd()
        .env("PATH", "/usr/bin:/bin")
        .env("HOME", cli._tmp.path())
        .args(["agent", "open", "-p", "proj", "-w", "tb-1"])
        .args(["--agent", "cursor"])
        .assert()
        .failure()
        .stderr(contains("cursor-agent is not installed"))
        .stderr(contains("https://cursor.com/install"));
}

/// Opens a cursor agent with a stand-in `cursor-agent`, which is not on PATH.
#[cfg(unix)]
fn open_cursor(cli: &Cli, body: &str) -> assert_cmd::assert::Assert {
    use std::os::unix::fs::PermissionsExt;
    cli.cmd().args(["w", "add", "tb-1"]).assert().success();
    let home = cli._tmp.path().join("home");
    let exe = home.join(".local/bin/cursor-agent");
    std::fs::create_dir_all(exe.parent().unwrap()).unwrap();
    std::fs::write(&exe, format!("#!/bin/sh\n{body}\n")).unwrap();
    std::fs::set_permissions(&exe, std::fs::Permissions::from_mode(0o755)).unwrap();
    cli.cmd()
        .env("PATH", "/usr/bin:/bin")
        .env("HOME", &home)
        .args(["agent", "open", "-p", "proj", "-w", "tb-1"])
        .args(["--agent", "cursor"])
        .timeout(std::time::Duration::from_secs(20))
        .assert()
}

#[test]
#[cfg(unix)]
fn a_cursor_that_prints_its_chat_and_hangs_still_opens() {
    let cli = with_project();
    let body = "[ \"$1\" = create-chat ] || { echo \"opened $2\"; exit; }
echo 'A new version is available'; echo chat-1; exec sleep 600";
    open_cursor(&cli, body)
        .success()
        .stdout(contains("opened chat-1"));
}

#[test]
#[cfg(unix)]
fn a_cursor_that_makes_no_chat_is_an_error() {
    let cli = with_project();
    open_cursor(&cli, "echo 'no network' >&2; exit 3")
        .failure()
        .stderr(contains("no network"))
        .stderr(contains("create-chat failed (exit status: 3)"));
    let cli = with_project();
    open_cursor(&cli, "exit 0")
        .failure()
        .stderr(contains("returned no id"));
}

#[test]
#[cfg(unix)]
fn agent_open_finds_an_agent_outside_path() {
    let cli = with_project();
    open_cursor(&cli, "echo \"chat-$1\"")
        .success()
        .stdout(contains("chat---resume"));
    let record = cli.root.join("projects/proj/main/tb-1/agents/main.toml");
    let record = std::fs::read_to_string(record).unwrap();
    assert!(record.contains("chat-create-chat"), "{record}");
}

#[test]
fn agent_open_gui_leaves_a_request_for_the_app() {
    let cli = with_project();
    cli.cmd().args(["w", "add", "tb-1"]).assert().success();
    let open = |extra: &[&str]| {
        cli.cmd()
            .args(["agent", "open", "-p", "proj", "-w", "tb-1", "--gui"])
            .args(extra)
            .assert()
    };
    open(&["-t", "codex", "-m", "do it"])
        .success()
        .stdout(contains("codex 'main' in proj/main/tb-1 will open"));
    let agents = cli.root.join("projects/proj/main/tb-1/agents");
    let record = std::fs::read_to_string(agents.join("main.toml")).unwrap();
    assert!(record.contains("kind = \"codex\""), "{record}");
    let request = std::fs::read_dir(&agents)
        .unwrap()
        .map(|e| e.unwrap().path())
        .find(|p| p.extension().is_some_and(|e| e == "start"))
        .unwrap();
    let request = std::fs::read_to_string(request).unwrap();
    assert_eq!(request, "prompt = \"do it\"\n");

    std::fs::write(agents.join("main.lock"), std::process::id().to_string()).unwrap();
    open(&[]).failure().stderr(contains("already running"));
    open(&["--track"]).failure();
}

#[test]
#[cfg(unix)]
fn removing_what_runs_needs_force() {
    for rm in [&["w", "rm", "tb-1"][..], &["a", "rm", "tb-1/main"]] {
        let cli = with_project();
        cli.cmd().args(["w", "add", "tb-1"]).assert().success();
        let ws = cli.root.join("projects/proj/main/tb-1");
        write_agent(&ws, "main", "sid");
        let mut child = std::process::Command::new("sleep")
            .arg("60")
            .spawn()
            .unwrap();
        std::fs::write(ws.join("agents/main.lock"), child.id().to_string()).unwrap();
        let rm = || {
            let mut cmd = cli.cmd();
            cmd.args(rm).args(["-p", "proj"]);
            cmd
        };
        rm().assert()
            .failure()
            .stderr(contains("agent 'main' is running").and(contains("--force")));
        assert!(child.try_wait().unwrap().is_none(), "it still runs");
        assert!(ws.join("agents/main.toml").exists());

        let waiter = std::thread::spawn(move || child.wait().unwrap());
        rm().arg("-f").assert().success();
        assert!(!waiter.join().unwrap().success());
        assert!(!ws.join("agents/main.toml").exists());
    }
}

#[test]
fn setup_works_only_from_the_app() {
    let cli = Cli::new();
    cli.cmd()
        .env("HOME", cli._tmp.path())
        .arg("setup")
        .assert()
        .failure()
        .stderr(contains("only from inside mustr.app"));
    assert!(!cli.root.exists());
}

#[test]
#[cfg(unix)]
fn agent_open_track_reports_a_failed_agent() {
    let cli = with_project();
    cli.cmd().args(["w", "add", "tb-1"]).assert().success();
    let (path, _) = fake_claude(&cli, "exit 7");
    let open = |extra: &[&str]| {
        cli.cmd()
            .env("PATH", &path)
            .args(["agent", "open", "-p", "proj", "-w", "tb-1"])
            .args(extra)
            .assert()
    };
    open(&["--track"])
        .failure()
        .stderr(contains("claude failed (exit status: 7)"));
    open(&[]).success();
}
