#!/bin/bash
# Tests for the shell programs of the origin. They do not use SSH or the
# clipboard: stand-ins replace ssh and sshd. Run: bash plugin/tests/origin.test.sh
set -u

plugin=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/cpf-test.XXXXXX")
work=$(cd "$work" && pwd -P)
# shellcheck disable=SC2317  # The trap calls this function.
cleanup() {
  CLAUDE_PASTE_FILE_HOME=$work/origin "$plugin/origin/origind" stop >/dev/null 2>&1
  [ -n "${client:-}" ] && kill "$client" 2>/dev/null
  rm -rf "$work"
}
trap cleanup EXIT
failures=0

check() {
  if [ "$2" = "$3" ]; then
    echo "ok   $1"
  else
    echo "FAIL $1"
    echo "     expected: $3"
    echo "     received: $2"
    failures=$((failures + 1))
  fi
}

# Percent-encodes each byte that is not a letter, a digit or . _ ~ -
encode() {
  local out="" i c s=$1
  local LC_ALL=C
  for ((i = 0; i < ${#s}; i++)); do
    c=${s:i:1}
    case $c in
      [A-Za-z0-9._~-]) out+=$c ;;
      *) out+=$(printf '%%%02X' "'$c") ;;
    esac
  done
  printf '%s' "$out"
}

# Runs serve.sh as the origin server does. Prints "<exit code>: <output>".
serve() {
  local output code
  output=$(SSH_ORIGINAL_COMMAND="$1" "$plugin/origin/serve.sh" "$work/home" 2>&1)
  code=$?
  echo "$code: $output"
}

# ----- serve.sh -----
mkdir -p "$work/home" "$work/ok" "$work/secret"
printf '# test\n%s\n' "$work/ok" > "$work/home/allowed_dirs"
printf 'fine\n' > "$work/ok/It's (1) \$x.txt"
printf 'secret\n' > "$work/secret/key.txt"
ln -s "$work/secret/key.txt" "$work/ok/link.txt"
ln -s "$work/secret" "$work/ok/dirlink"

odd=$(encode "$work/ok/It's (1) \$x.txt")
check "ping" "$(serve ping)" "0: claude-paste-file 1"
check "stat of a file in an allowed folder" "$(serve "stat $odd")" "0: file 5"
check "get of a file in an allowed folder" "$(serve "get $odd")" "0: fine"
check "stat of a folder" "$(serve "stat $(encode "$work/ok")")" "0: dir"
check "stat of a path that does not exist" "$(serve "stat $(encode "$work/ok/none")")" "0: missing"
check "stat of a file outside the allow list" "$(serve "stat $(encode "$work/secret/key.txt")")" "0: refused"
check "get of a file outside the allow list" "$(serve "get $(encode "$work/secret/key.txt")")" "1: "
check "get through a symbolic link that goes out" "$(serve "get $(encode "$work/ok/link.txt")")" "1: "
check "get through a folder link that goes out" "$(serve "get $(encode "$work/ok/dirlink/key.txt")")" "1: "
check "get with .. that goes out" "$(serve "get $(encode "$work/ok/../secret/key.txt")")" "1: "
check "a path that is not encoded" "$(serve "get /etc/passwd;id")" "2: claude-paste-file: the path is not percent-encoded"
check "a shell command" "$(serve "id")" "2: claude-paste-file: unknown request"
check "clipboard without the agent" "$(serve clipboard)" "1: claude-paste-file: the clipboard agent does not run"
rm "$work/home/allowed_dirs"
check "get without an allow list" "$(serve "get $odd")" "1: "

# ----- ssh-block.sh -----
config=$work/config
block() {
  "$plugin/origin/ssh-block.sh" "$config" "$1"
}
printf 'Host first\n  User a\n\nHost *\n  ServerAliveInterval 30\n' > "$config"
before=$(cat "$config")

printf 'Host one\n  Port 1\n' | block "# marker: one"
check "add a block" "$(cat "$config")" "$before

# marker: one
Host one
  Port 1"

printf 'Host two\n  Port 2\n  User b\n' | block "# marker: two"
printf 'Host one\n  Port 11\n' | block "# marker: one"
check "replace a block and keep the others" "$(cat "$config")" "$before

# marker: two
Host two
  Port 2
  User b

# marker: one
Host one
  Port 11"

printf 'Host one\n  Port 11\n' | block "# marker: one"
check "the same block again changes nothing" "$(grep -c '^# marker: one$' "$config")" "1"

block "# marker: two" </dev/null
block "# marker: one" </dev/null
check "remove the blocks" "$(cat "$config")" "$before"

block "# marker: none" </dev/null
check "remove a block that is not there" "$(cat "$config")" "$before"

rm "$config"
printf 'Host one\n  Port 1\n' | block "# marker: one"
check "a new file" "$(cat "$config")" "# marker: one
Host one
  Port 1"

ln -s "$config" "$work/link"
printf 'Host two\n  Port 2\n' | "$plugin/origin/ssh-block.sh" "$work/link" "# marker: two"
check "a symbolic link stays a link" "$([ -L "$work/link" ] && grep -c '^Host two$' "$config")" "1"

# ----- origind: the return port -----
# The stand-in for ssh. The control socket is a file: the connection that
# holds the return port "runs" while the file exists.
mkdir -p "$work/stub"
cat > "$work/stub/ssh" <<'STUB'
#!/bin/bash
sock="" op="" master=no prev=""
for arg in "$@"; do
  case $prev in
    -S) sock=$arg ;;
    -O) op=$arg ;;
  esac
  [ "$arg" = -M ] && master=yes
  prev=$arg
done
echo "$*" >> "$STUB_STATE/log"
case $op in
  check) [ -n "$sock" ] && [ -f "$sock" ] ;;
  exit) rm -f "$sock" ;;
  forward)
    if [ -f "$STUB_STATE/port-in-use" ]; then echo "remote port forwarding failed" >&2; exit 255; fi
    ;;
  *)
    if [ -f "$STUB_STATE/no-connection" ]; then echo "Permission denied (publickey)." >&2; exit 255; fi
    [ $master = no ] || : > "$sock"
    ;;
esac
STUB
# The stand-in for sshd: a process that only waits.
cat > "$work/stub/sshd" <<'STUB'
#!/bin/bash
if [ "${1:-}" = wait ]; then
  while :; do sleep 1; done
fi
"$0" wait >/dev/null 2>&1 &
echo $! > "$(awk '$1 == "PidFile" { print $2 }' "$2")"
STUB
chmod +x "$work/stub/ssh" "$work/stub/sshd"

origind=$plugin/origin/origind
tunnel=$work/origin/tunnels/user@host.test
export CLAUDE_PASTE_FILE_HOME=$work/origin CLAUDE_PASTE_FILE_POLL=1 STUB_STATE=$work/stub
PATH=$work/stub:$PATH

# Starts a process that runs "origind connect" as an SSH connection does,
# then continues to run. 'client' gets its process id.
connect() {
  bash -c '"$0" connect user@host.test "$1" 47002; exec sleep 300' "$origind" "$1" >/dev/null 2>&1 &
  client=$!
}
port_status() {
  "$origind" status | grep '^return port'
}
# Counts the lines of the log of the stand-in for ssh that have the text '$1'.
logged() {
  grep -c -- "$1" "$STUB_STATE/log"
}
# Waits until the command '$2' prints '$3', for 20 seconds at most.
check_soon() {
  local n
  for ((n = 0; n < 100; n++)); do
    [ "$($2)" = "$3" ] && break
    sleep 0.2
  done
  check "$1" "$($2)" "$3"
}
forwards() {
  logged "-O forward -R 127.0.0.1:47001:127.0.0.1:47002 x"
}
# Counts the SSH connections that use the return port.
users() {
  find "$tunnel/clients" -type f | wc -l | tr -d ' '
}
# Stops the process '$1' that 'connect' started.
disconnect() {
  kill "$1"
  wait "$1" 2>/dev/null
}

"$origind" restart 47002
check "restart without a return port" "$?" "0"
"$origind" connect >/dev/null 2>&1
check "origind connect without a host" "$?" "2"
"$origind" connect user@host.test port >/dev/null 2>&1
check "origind connect with a bad port" "$?" "2"

connect 47001
check_soon "connect opens the return port" port_status "return port 47001 on user@host.test: open"
check "the remote host gets the request for the port" "$(forwards)" "1"
check "the connection ignores the forwards and the LocalCommand of the SSH config" \
  "$(logged "^-f -N -T -M .*BatchMode=yes.*ClearAllForwardings=yes.*PermitLocalCommand=no.* user@host.test$")" "1"

first=$client
watcher=$(cat "$tunnel/watch.pid")
connect 47001
check_soon "a second connection is a second user of the port" users "2"
check "a second connection starts no second watcher" "$(cat "$tunnel/watch.pid")" "$watcher"
disconnect "$first"

rm "$tunnel/sock"
check_soon "the port opens again after the connection that holds it stops" forwards "2"

: > "$STUB_STATE/port-in-use"
rm "$tunnel/sock"
check_soon "a port that is in use" port_status "return port 47001 on user@host.test: closed: user@host.test did not open port 47001. A different SSH connection can hold the port."
rm "$STUB_STATE/port-in-use"
check_soon "the port opens when it is free again" port_status "return port 47001 on user@host.test: open"

: > "$STUB_STATE/no-connection"
rm "$tunnel/sock"
check_soon "no connection to the host" port_status "return port 47001 on user@host.test: closed: SSH did not connect to user@host.test. Permission denied (publickey)."
rm "$STUB_STATE/no-connection"
check_soon "the port opens when the host connects again" port_status "return port 47001 on user@host.test: open"

"$origind" restart 47002
check "restart with a return port" "$?" "0"
check_soon "restart keeps a port that is in use" port_status "return port 47001 on user@host.test: open"

disconnect "$client"
check_soon "the port closes after the last connection stops" port_status ""
check "the connection that held the port stopped" "$([ -e "$tunnel/sock" ] || echo gone)" "gone"

connect 47003
check_soon "a different return port replaces the first one" port_status "return port 47003 on user@host.test: open"
"$origind" disconnect user@host.test
check "disconnect closes the port" "$(port_status)" ""
check "disconnect removes the folder of the port" "$([ -e "$tunnel" ] || echo gone)" "gone"
disconnect "$client"

"$origind" stop
check "stop without a return port" "$?" "0"
check "stop" "$("$origind" status)" "server: does not run
clipboard agent: does not run"

# ----- usage -----
"$plugin/origin/setup.sh" >/dev/null 2>&1
check "setup.sh without a host" "$?" "2"
"$plugin/origin/uninstall.sh" >/dev/null 2>&1
check "uninstall.sh without a host" "$?" "2"
"$plugin/allow-read.sh" --bad >/dev/null 2>&1
check "allow-read.sh with a bad option" "$?" "2"

echo
if [ "$failures" -eq 0 ]; then
  echo "All tests passed."
else
  echo "$failures test(s) failed."
  exit 1
fi
