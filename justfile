label := "io.github.jottr.whisker"
prefix := env_var_or_default("PREFIX", env_var("HOME") / ".local")
agent := env_var("HOME") / "Library/LaunchAgents" / label + ".plist"
log := env_var("HOME") / "Library/Logs/whisker.log"
config := env_var_or_default("XDG_CONFIG_HOME", env_var("HOME") / ".config") / "whisker/whisker.toml"
# A stable signing identity keeps the Accessibility grant across rebuilds;
# ad-hoc (the default) means granting it again after every install. See README.
identity := env_var_or_default("WHISKER_SIGN_IDENTITY", "-")
level := env_var_or_default("WHISKER_LOG", "info")

default:
    @just --list

build:
    swift build
    # Signing the dev binary too: an Accessibility grant follows the code
    # signature, so with a stable WHISKER_SIGN_IDENTITY it survives rebuilds.
    codesign --force --sign "{{identity}}" .build/debug/whisker

check: build
    swift run whisker selftest
    plutil -lint launchagent.plist.in

probe *ARGS:
    swift run whisker probe {{ARGS}}

# Print a config for the mice attached right now (or for models you name).
init *ARGS:
    swift run whisker init {{ARGS}}

# Add a mouse to an existing config, asking about each one found.
adopt *ARGS:
    swift run whisker adopt {{ARGS}}

# Run the built binary directly, not through `swift run`: the wrapper leaves
# whisker outside the terminal's process group, where ctrl-c never reaches it.
run *ARGS: build
    .build/debug/whisker run {{ARGS}}

# Run in the foreground and watch everything it does.
watch *ARGS: build
    .build/debug/whisker run -v {{ARGS}}

# Build, sign, and start whisker at login.
install:
    #!/usr/bin/env bash
    set -euo pipefail
    swift build -c release
    mkdir -p "{{prefix}}/bin" "$(dirname "{{config}}")" "$HOME/Library/LaunchAgents"
    cp .build/release/whisker "{{prefix}}/bin/whisker"
    codesign --force --sign "{{identity}}" "{{prefix}}/bin/whisker"
    # Seeded from the mice attached right now, so the aliases and buttons are
    # the real ones; whisker.example.toml stays the syntax reference.
    [ -f "{{config}}" ] || "{{prefix}}/bin/whisker" init --config "{{config}}"
    sed -e 's|@LABEL@|{{label}}|' -e 's|@BIN@|{{prefix}}/bin/whisker|' -e 's|@LOG@|{{log}}|' \
        -e 's|@LOG_LEVEL@|{{level}}|' launchagent.plist.in > "{{agent}}"
    launchctl bootout "gui/$(id -u)/{{label}}" 2>/dev/null || true
    launchctl bootstrap "gui/$(id -u)" "{{agent}}"
    echo "installed {{prefix}}/bin/whisker; config {{config}}"
    echo "grant Accessibility to {{prefix}}/bin/whisker, then run: just restart"

# Stop whisker and remove the agent. Leaves the config alone.
uninstall:
    #!/usr/bin/env bash
    set -euo pipefail
    launchctl bootout "gui/$(id -u)/{{label}}" 2>/dev/null || true
    rm -f "{{agent}}" "{{prefix}}/bin/whisker"
    echo "removed. if a button is dead, power the mouse off and on"

# Re-read the config now (it also reloads by itself when you save).
reload:
    swift run whisker reload

restart:
    launchctl kickstart -k "gui/$(id -u)/{{label}}"

logs:
    tail -f "{{log}}"
