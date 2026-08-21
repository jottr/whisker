label := "io.github.jottr.whisker"
prefix := env_var_or_default("PREFIX", env_var("HOME") / ".local")
agent := env_var("HOME") / "Library/LaunchAgents" / label + ".plist"
log := env_var("HOME") / "Library/Logs/whisker.log"
config := env_var_or_default("XDG_CONFIG_HOME", env_var("HOME") / ".config") / "whisker/whisker.toml"
# A stable signing identity keeps the Accessibility grant across rebuilds;
# ad-hoc ("-", the fallback) means granting it again after every install.
# `just cert` makes the "whisker" identity this picks up. See README.
identity := env_var_or_default("WHISKER_SIGN_IDENTITY", `security find-identity -v -p codesigning | grep -q '"whisker"' && echo whisker || echo -`)
level := env_var_or_default("WHISKER_LOG", "info")

default:
    @just --list

build:
    swift build
    # Signing the dev binary too: an Accessibility grant follows the code
    # signature, so with a stable WHISKER_SIGN_IDENTITY it survives rebuilds.
    codesign --force --sign "{{identity}}" .build/debug/whisker

# Make the signing identity once, so the Accessibility grant survives rebuilds.
cert:
    #!/usr/bin/env bash
    # Trusting the certificate is a keychain change, so macOS asks for your
    # login password partway through.
    set -euo pipefail
    keychain="$HOME/Library/Keychains/login.keychain-db"
    if security find-identity -v -p codesigning | grep -q '"whisker"'; then
        echo "identity 'whisker' is already there"
        exit 0
    fi
    dir=$(mktemp -d)
    trap 'rm -rf "$dir"' EXIT
    # /usr/bin/openssl, not whatever is on PATH: LibreSSL still writes PKCS#12
    # with the ciphers Security.framework can import. OpenSSL 3 defaults cannot.
    /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj "/CN=whisker" \
        -addext "basicConstraints=critical,CA:false" \
        -addext "keyUsage=critical,digitalSignature" \
        -addext "extendedKeyUsage=critical,codeSigning" \
        -keyout "$dir/key.pem" -out "$dir/cert.pem"
    # A throwaway password, not an empty one: `security import` rejects the MAC
    # on empty-password PKCS#12. The bundle is deleted on exit either way.
    pw=$(/usr/bin/openssl rand -hex 16)
    /usr/bin/openssl pkcs12 -export -inkey "$dir/key.pem" -in "$dir/cert.pem" \
        -name whisker -out "$dir/whisker.p12" -passout "pass:$pw"
    security import "$dir/whisker.p12" -k "$keychain" -P "$pw" -T /usr/bin/codesign
    # Your trust store, not the system one, so this needs no sudo. Adding the
    # cert again may say it exists; the identity check below is the real test.
    security add-trusted-cert -r trustRoot -p codeSign -k "$keychain" "$dir/cert.pem" || true
    security find-identity -v -p codesigning | grep -q '"whisker"'
    echo "created identity 'whisker'; now run: just install"

check: build
    swift run whisker selftest
    plutil -lint launchagent.plist.in

probe *ARGS:
    swift run whisker probe {{ARGS}}

# Write a config for the mice attached right now (or for models you name);
# if one exists, offer the mice missing from it instead.
setup *ARGS:
    swift run whisker setup {{ARGS}}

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
    [ -f "{{config}}" ] || "{{prefix}}/bin/whisker" setup --config "{{config}}"
    sed -e 's|@LABEL@|{{label}}|' -e 's|@BIN@|{{prefix}}/bin/whisker|' -e 's|@LOG@|{{log}}|' \
        -e 's|@LOG_LEVEL@|{{level}}|' launchagent.plist.in > "{{agent}}"
    launchctl bootout "gui/$(id -u)/{{label}}" 2>/dev/null || true
    # bootout returns before launchd has finished tearing the old job down, and
    # bootstrapping into that window fails with "Input/output error" — which is
    # why the first install after a change used to need running twice.
    for _ in $(seq 25); do
        launchctl print "gui/$(id -u)/{{label}}" >/dev/null 2>&1 || break
        sleep 0.2
    done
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

# Regenerate docs/assets/logo.svg. See tools/logo/README.md.
logo *ARGS:
    tools/logo/build.sh {{ARGS}}
