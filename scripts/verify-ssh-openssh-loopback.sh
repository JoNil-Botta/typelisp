#!/usr/bin/env sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"

skip() {
    printf '[ssh-interop] SKIP: %s\n' "$*"
    exit 0
}

fail_fixture() {
    printf '[ssh-interop] FAIL: %s\n' "$*" >&2
    if [ -f "$run_dir/sshd.log" ]; then
        cat "$run_dir/sshd.log" >&2
    fi
    exit 1
}

[ "$(uname -s)" = Linux ] || skip "disposable sshd fixture runs on Linux"
sshd=$(command -v sshd || true)
if [ -z "$sshd" ]; then
    for candidate in /usr/sbin/sshd /usr/bin/sshd; do
        if [ -x "$candidate" ]; then
            sshd=$candidate
            break
        fi
    done
fi
[ -n "$sshd" ] || skip "sshd is missing (install openssh-server)"
command -v ssh-keygen >/dev/null 2>&1 || skip "ssh-keygen is missing"
command -v timeout >/dev/null 2>&1 || skip "timeout is missing"
[ "$(id -u)" -ne 0 ] || skip "requires an unprivileged login account"
user=$(id -un) || skip "current UID has no login name"
case "$user" in
    ''|*[!a-zA-Z0-9_.-]*) skip "login name is unsuitable for the fixture" ;;
esac

. "$ROOT/scripts/lib-gate.sh"
gate_compiler
gate_compiler_absolute
gate_require_compiler

umask 077
export LC_ALL=C
unset SSH_AUTH_SOCK SSH_AGENT_PID
work="$ROOT/target/exp/ssh-openssh-loopback"
mkdir -p "$work"
run_dir=$(mktemp -d "$work/run.XXXXXXXX")
daemon_pid=

stop_daemon() {
    if [ -n "$daemon_pid" ]; then
        kill "$daemon_pid" 2>/dev/null || true
        wait "$daemon_pid" 2>/dev/null || true
        daemon_pid=
    fi
}

cleanup() {
    stop_daemon
    rm -rf -- "$run_dir"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

timeout -k 2s 5s ssh-keygen -q -t ed25519 -N '' -f "$run_dir/host"
timeout -k 2s 5s ssh-keygen -q -t ed25519 -N '' -f "$run_dir/client"
timeout -k 2s 30s ssh-keygen -q -t rsa -b 3072 -N '' -f "$run_dir/client-rsa"
cat "$run_dir/client.pub" "$run_dir/client-rsa.pub" > "$run_dir/authorized_keys"

host=127.0.0.1
port=$(( 49152 + $$ % 15000 ))
sshd_extra=
write_config() {
    cat > "$run_dir/sshd.conf" <<CONFIG
AddressFamily inet
ListenAddress $host
Port $port
HostKey "$run_dir/host"
PidFile "$run_dir/sshd.pid"
AuthorizedKeysFile "$run_dir/authorized_keys"
AllowUsers $user
PermitRootLogin no
AuthenticationMethods publickey
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM no
StrictModes no
DisableForwarding yes
PermitTTY no
PermitUserRC no
UseDNS no
LoginGraceTime 15
KexAlgorithms curve25519-sha256
HostKeyAlgorithms ssh-ed25519
PubkeyAcceptedAlgorithms ssh-ed25519,rsa-sha2-512,rsa-sha2-256
Ciphers aes128-gcm@openssh.com
Compression no
LogLevel VERBOSE
$sshd_extra
CONFIG
}

write_config
if ! timeout -k 2s 5s "$sshd" -t -e -f "$run_dir/sshd.conf" > "$run_dir/sshd.log" 2>&1; then
    if grep -Fq 'Missing privilege separation directory:' "$run_dir/sshd.log"; then
        skip "$(cat "$run_dir/sshd.log")"
    fi
    if grep -Fq 'Privilege separation user' "$run_dir/sshd.log"; then
        skip "$(cat "$run_dir/sshd.log")"
    fi
    fail_fixture "sshd config validation failed"
fi

source="$ROOT/tests/fixtures/ssh_openssh_loopback.tl"
bin="$run_dir/client-test"
"$COMPILER" build "$source" -o "$bin" --target linux-x86_64 \
    --stdlib-root "$ROOT/stdlib" --stdlib-root "$ROOT"

# The banner-ready message comes from our daemon. Retry only a reported bind
# collision, and never connect based on a probe of an unknown listener.
start_daemon() {
    ready=0
    for attempt in 1 2 3 4; do
        write_config
        # Outlives the wrong-pin, Ed25519 and RSA clients (15 + 35 + 125 s).
        timeout -k 2s 180s "$sshd" -D -e -f "$run_dir/sshd.conf" > "$run_dir/sshd.log" 2>&1 &
        daemon_pid=$!
        polls=0
        while [ "$polls" -lt 100 ]; do
            if grep -Fq "Server listening on $host port $port." "$run_dir/sshd.log"; then
                ready=1
                break 2
            fi
            if ! kill -0 "$daemon_pid" 2>/dev/null; then
                break
            fi
            sleep 0.05
            polls=$(( polls + 1 ))
        done
        stop_daemon
        if ! grep -Fq 'Address already in use' "$run_dir/sshd.log"; then
            fail_fixture "sshd did not become ready"
        fi
        port=$(( port + 1 ))
    done
    [ "$ready" -eq 1 ] || fail_fixture "sshd loopback ports were occupied"
}
start_daemon

read -r algorithm host_key comment < "$run_dir/host.pub"
[ "$algorithm" = ssh-ed25519 ] && [ -n "$host_key" ] || fail_fixture "generated host public key is malformed"
read -r algorithm wrong_key comment < "$run_dir/client.pub"
[ "$algorithm" = ssh-ed25519 ] && [ -n "$wrong_key" ] && [ "$wrong_key" != "$host_key" ] ||
    fail_fixture "generated client public key is not a distinct Ed25519 key"

timeout -k 2s 15s "$bin" "$host" "$port" "$user" "[$host]:$port ssh-ed25519 $wrong_key" "$run_dir/client" wrong-pin ||
    fail_fixture "wrong-pin rejection check failed"
if ! timeout -k 2s 35s "$bin" "$host" "$port" "$user" "[$host]:$port ssh-ed25519 $host_key" "$run_dir/client" exec; then
    if grep -F "User $user " "$run_dir/sshd.log" |
        grep -Eq 'not allowed because (account is locked|shell .* does not exist|shell .* is not executable)'; then
        skip "sshd cannot log in as the current UID"
    fi
    fail_fixture "authenticated SSH exec check failed"
fi
read -r algorithm rsa_key comment < "$run_dir/client-rsa.pub"
[ "$algorithm" = ssh-rsa ] && [ -n "$rsa_key" ] || fail_fixture "generated client public key is not an RSA key"
# The fixture allows 90 s for the RSA-3072 key import before its 20 s connection.
timeout -k 2s 125s "$bin" "$host" "$port" "$user" "[$host]:$port ssh-ed25519 $host_key" "$run_dir/client-rsa" exec ||
    fail_fixture "RSA-authenticated SSH exec check failed"
grep -Eq "Accepted publickey for $user from .* ssh2: RSA SHA256:" "$run_dir/sshd.log" ||
    fail_fixture "sshd did not accept the RSA client key"
printf '[ssh-interop] PASS: wrong host pin rejected, Ed25519 and RSA auth and exec verified on loopback\n'

# Git upload-pack phase (#7080) on its own daemon instances: a daemon that
# accepts GIT_PROTOCOL serves protocol v2; the default environment policy
# refuses the env request and the exec on the same channel fetches v0. Both
# fetch refs and a pack from real git-upload-pack over one authenticated
# connection and one exec session, and verify every object.
stop_daemon
command -v git >/dev/null 2>&1 || fail_fixture "git is missing (the Git upload-pack phase needs it)"
repo="$run_dir/repo"
git init -q "$repo" || fail_fixture "git init failed"
git -C "$repo" symbolic-ref HEAD refs/heads/main
mkdir "$repo/dir"
printf 'typelisp\n' > "$repo/README"
printf 'fixture\n' > "$repo/dir/file"
git -C "$repo" add README dir/file
git -C "$repo" -c user.name=typelisp -c user.email=typelisp@example.invalid \
    -c commit.gpgsign=false commit -q -m fixture || fail_fixture "git commit failed"
head=$(git -C "$repo" rev-parse refs/heads/main)
objects=$(git -C "$repo" rev-list --objects refs/heads/main | wc -l | tr -d ' ')

git_bin="$run_dir/git-client"
"$COMPILER" build "$ROOT/tests/fixtures/git_ssh_upload_pack_loopback.tl" -o "$git_bin" \
    --target linux-x86_64 --stdlib-root "$ROOT/stdlib" --stdlib-root "$ROOT" \
    --stdlib-root "$ROOT/src"

run_git_phase() {
    sshd_extra=$1
    # The previous daemon's log still says it was listening on this port.
    rm -f "$run_dir/sshd.log"
    start_daemon
    timeout -k 2s 60s "$git_bin" "$host" "$port" "$user" "[$host]:$port ssh-ed25519 $host_key" \
        "$run_dir/client" "ssh://$user@$host:$port$repo" "$2" "$head" "$objects" ||
        fail_fixture "Git upload-pack $2 fetch failed"
    stop_daemon
    [ "$(grep -c 'Accepted publickey for ' "$run_dir/sshd.log")" = 1 ] ||
        fail_fixture "Git upload-pack $2 fetch did not use exactly one connection"
    [ "$(grep -c 'Starting session: command ' "$run_dir/sshd.log")" = 1 ] ||
        fail_fixture "Git upload-pack $2 fetch did not use exactly one exec channel"
}
run_git_phase 'AcceptEnv GIT_PROTOCOL' v2
run_git_phase '' v0
printf '[ssh-interop] PASS: Git upload-pack v2 and env-refused v0 fetches verified on loopback\n'
