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

host=127.0.0.1
port=$(( 49152 + $$ % 15000 ))
write_config() {
    cat > "$run_dir/sshd.conf" <<CONFIG
AddressFamily inet
ListenAddress $host
Port $port
HostKey "$run_dir/host"
PidFile "$run_dir/sshd.pid"
AuthorizedKeysFile "$run_dir/client.pub"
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
PubkeyAcceptedAlgorithms ssh-ed25519
Ciphers aes128-gcm@openssh.com
Compression no
LogLevel VERBOSE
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

source="$ROOT/tests/integration/ssh_openssh_loopback.tl"
bin="$run_dir/client-test"
"$COMPILER" build "$source" -o "$bin" --target linux-x86_64 \
    --stdlib-root "$ROOT/stdlib" --stdlib-root "$ROOT"

# The banner-ready message comes from our daemon. Retry only a reported bind
# collision, and never connect based on a probe of an unknown listener.
ready=0
for attempt in 1 2 3 4; do
    write_config
    timeout -k 2s 60s "$sshd" -D -e -f "$run_dir/sshd.conf" > "$run_dir/sshd.log" 2>&1 &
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
printf '[ssh-interop] PASS: wrong host pin rejected, Ed25519 auth and exec verified on loopback\n'
