import Foundation

public enum SafetyPolicy {
    private static let blockedApps: Set<String> = [
        "com.apple.terminal", "com.googlecode.iterm2", "dev.warp.warp-stable", "com.mitchellh.ghostty",
        "net.kovidgoyal.kitty", "org.alacritty", "com.github.wez.wezterm", "co.zeit.hyper", "org.tabby",
        "com.apple.scripteditor2", "com.apple.automator", "com.apple.keychainaccess", "com.apple.passwords",
        "com.1password.1password", "com.bitwarden.desktop", "com.apple.securityagent", "com.apple.loginwindow",
        "com.apple.localauthentication.uiagent", "com.agilebits.onepassword7", "com.1password.1password-launcher",
        "com.apple.shortcuts", "com.apple.security.authorizationhost", "com.lastpass.lastpassmacdesktop",
    ]

    private static let allowedChords: Set<String> = [
        "cmd+a", "cmd+c", "cmd+v", "cmd+x", "cmd+z", "cmd+shift+z", "cmd+f", "cmd+s", "cmd+l",
        "cmd+q", "cmd+w", "cmd+delete", "cmd+shift+delete", "cmd+opt+delete", "cmd+shift+d",
        "shift+tab", "cmd+left", "cmd+right", "cmd+up", "cmd+down", "opt+left", "opt+right",
        "shift+left", "shift+right", "shift+up", "shift+down",
    ]

    public static func isBlocked(app: String) -> Bool {
        blockedApps.contains(app.lowercased())
    }

    public static func isBlocked(_ chord: KeyChord) -> Bool {
        !chord.modifiers.isEmpty && !allowedChords.contains(chord.description)
    }
}
