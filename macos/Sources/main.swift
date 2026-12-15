import AppKit

// Agents inherit this process's environment. Started from inside an agent's own
// terminal, they would take themselves for nested sessions.
for name in ProcessInfo.processInfo.environment.keys
where name == "CLAUDECODE" || name.hasPrefix("CLAUDE_") && name != "CLAUDE_CONFIG_DIR" || name.hasPrefix("CMUX_")
    || name == "MUSTR_AGENT_STATE" || name == "NO_COLOR"
{
    unsetenv(name)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
