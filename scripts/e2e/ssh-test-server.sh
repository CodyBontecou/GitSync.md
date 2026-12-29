#!/usr/bin/env bash
# Throwaway SSH git server for e2e tests that need a real, unknown SSH host key.
#
# The iOS simulator shares the Mac's network, so the app reaches it at
# 127.0.0.1:2222 through the real libgit2/libssh2 path (no DEBUG fixture).
# A fresh host key is made on every `start`, so the app has never seen it.
# No client key is authorized until `authorize`; the repo has one README commit.
#
#   scripts/e2e/ssh-test-server.sh start   # prints the ssh:// URL to clone
#   scripts/e2e/ssh-test-server.sh url
#   scripts/e2e/ssh-test-server.sh fingerprint
#   scripts/e2e/ssh-test-server.sh authorize < key.pub   # allow a client key
#   scripts/e2e/ssh-test-server.sh stop
#
# State lives in .argent/e2e-fixtures/sshd (gitignored). Override with SSHD_DIR.
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
dir="${SSHD_DIR:-$root/.argent/e2e-fixtures/sshd}"
port="${SSHD_PORT:-2222}"

# The repo is served as /notes.git whatever SSHD_DIR is: a ForceCommand maps
# it to the fixture repo, so the URL stays short and the same on every Mac.
url() { echo "ssh://$(id -un)@127.0.0.1:$port/notes.git"; }

stop() {
  if [[ -f "$dir/sshd.pid" ]]; then
    kill "$(cat "$dir/sshd.pid")" 2>/dev/null || true
    rm -f "$dir/sshd.pid"
  fi
}

case "${1:-}" in
  start)
    stop
    mkdir -p "$dir"
    rm -f "$dir/hostkey" "$dir/hostkey.pub"
    ssh-keygen -q -t ed25519 -N '' -f "$dir/hostkey"
    : > "$dir/authorized_keys"
    if [[ ! -d "$dir/notes.git" ]]; then
      git init -q --bare -b main "$dir/notes.git"
      seed="$(mktemp -d)"
      git -C "$seed" init -q -b main
      printf '# SSH e2e fixture\n' > "$seed/README.md"
      git -C "$seed" add README.md
      git -C "$seed" -c user.name=e2e -c user.email=e2e@example.com commit -q -m "Base commit"
      git -C "$seed" push -q "$dir/notes.git" main
      rm -rf "$seed"
    fi
    cat > "$dir/git-command.sh" <<'GIT'
#!/bin/sh
# ForceCommand: allow only git fetch/push of /notes.git, mapped to this dir.
case "$SSH_ORIGINAL_COMMAND" in
  "git-upload-pack '/notes.git'"|"git-upload-pack '/notes.git/'") exec git-upload-pack "$(dirname "$0")/notes.git" ;;
  "git-receive-pack '/notes.git'"|"git-receive-pack '/notes.git/'") exec git-receive-pack "$(dirname "$0")/notes.git" ;;
  *) echo "only /notes.git is served" >&2; exit 1 ;;
esac
GIT
    chmod +x "$dir/git-command.sh"
    cat > "$dir/sshd_config" <<CONF
Port $port
ListenAddress 127.0.0.1
HostKey $dir/hostkey
PidFile $dir/sshd.pid
AuthorizedKeysFile $dir/authorized_keys
UsePAM no
PasswordAuthentication no
KbdInteractiveAuthentication no
StrictModes no
ForceCommand $dir/git-command.sh
CONF
    /usr/sbin/sshd -f "$dir/sshd_config" -E "$dir/sshd.log"
    for _ in 1 2 3 4 5 6 7 8 9 10; do
      ssh-keyscan -p "$port" 127.0.0.1 >/dev/null 2>&1 && break
      sleep 0.3
    done
    url
    ;;
  url) url ;;
  authorize)
    key="$(cat)"
    [[ "$key" == ssh-* ]] || { echo "authorize: expected an OpenSSH public key on stdin" >&2; exit 65; }
    grep -qxF "$key" "$dir/authorized_keys" 2>/dev/null || echo "$key" >> "$dir/authorized_keys"
    ;;
  fingerprint) ssh-keygen -lf "$dir/hostkey.pub" | awk '{print $2}' ;;
  stop) stop ;;
  *) echo "usage: $0 start|url|fingerprint|authorize|stop" >&2; exit 64 ;;
esac
