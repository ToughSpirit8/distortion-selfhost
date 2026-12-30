#!/usr/bin/env bash
# Run in a disposable Linux container: the installer's questions, answered through a real terminal (script(1)).
set -Eeuo pipefail
[[ -f /.dockerenv && ${VPS_OPTIMIZE_TEST_CONTAINER:-} == 1 ]] || { echo 'disposable Docker test container required' >&2; exit 1; }
repo=$(cd -- "$(dirname -- "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
fail() { echo "FAIL: $*" >&2; cat "$work/screen" >&2 || true; exit 1; }

# shellcheck disable=SC2016 # expanded when lib.sh is sourced
{ sed '$d' "$repo/install.sh"; echo 'trap - ERR; open_tty; [[ $HAVE_TTY == 1 ]] || exit 9'; } >"$work/lib.sh"

# answer 'code' line…: runs the code in a terminal, types the lines, and leaves what it wrote to $OUT in $work/out
answer() {
  local code=$1; shift
  : >"$work/out"
  printf 'source %s\nOUT=%s\n%s\n' "$work/lib.sh" "$work/out" "$code" >"$work/run.sh"
  { sleep 1; for line in "$@"; do printf '%s\n' "$line"; sleep 0.4; done; sleep 0.5; } |
    timeout 30 script -qec "bash $work/run.sh" /dev/null >"$work/screen" 2>&1 || true
}
got() { [[ $(cat "$work/out") == "$1" ]] || fail "$2: got '$(cat "$work/out")', expected '$1'"; }

# shellcheck disable=SC2016 # expanded by the script under test
{
answer 'ask Name old.example.com; echo "$REPLY" >$OUT' ''
got old.example.com "Enter takes the default"
grep -q 'Name (default: old.example.com): ' "$work/screen" || fail "the default is not shown"
answer 'ask Name old.example.com; echo "$REPLY" >$OUT' new.example.com
got new.example.com "what is typed is the whole answer"
answer 'choose Which 2 a b c; echo "$REPLY" >$OUT' ''
got 2 "Enter takes the default choice"
answer 'choose Which 2 a b c; echo "$REPLY" >$OUT' 9 3
got 3 "a wrong choice is asked again"
answer 'ask_opt Email me@example.com; echo "<$REPLY>" >$OUT' ''
got '<me@example.com>' "Enter keeps an optional default"
answer 'ask_opt Email me@example.com; echo "<$REPLY>" >$OUT' -
got '<>' "- clears an optional default"
answer 'ask_opt Email ""; echo "<$REPLY>" >$OUT' ''
got '<>' "Enter skips where there is no default"
echo 'PASS: defaults are shown, taken on Enter and never typed in'

# ---- DuckDNS. The account holds "myserver" once $work/added is there (the person added it on the website).
stub="
curl() { case \$* in *domains=myserver\\&token=tok-1\\&*) if [[ -e $work/added ]]; then printf OK; else printf KO; touch $work/added; fi ;; *) printf KO ;; esac; }
resolve_a() { if [[ \$1 == here.duckdns.org ]]; then echo 203.0.113.7; fi; }
wait_dns() { :; }
NODE_PUBLIC_IP=203.0.113.7; GATEWAY_DOMAIN=; LIVEKIT_DOMAIN=; TURN_DOMAIN=
choose_domains
echo \"\$GATEWAY_DOMAIN \$DUCKDNS_SUB <\$DUCKDNS_TOK>\" >\$OUT"
# An email; then a name that is not on the account yet; added there, it is tried again.
answer "$stub" 3 me@example.com https://MyServer.duckdns.org/ tok-1 '' tok-1
got 'gateway.myserver.duckdns.org myserver <tok-1>' "a refused name is tried again"
grep -q 'not your email' "$work/screen" || fail "an email is not explained"
grep -q 'myserver is not in this account' "$work/screen" || fail "a refused name is not explained"
grep -q 'token is optional' "$work/screen" || fail "the token is not said to be optional"
if grep -q 'tok-1' <(grep -v '^tok-1' "$work/screen"); then fail "the token is printed"; fi
# No token: a name that points here goes on in silence, another one is said to need its address set.
answer "$stub" 3 here ''
got 'gateway.here.duckdns.org here <>' "no token, the name points here"
if grep -q 'Set the "current ip"' "$work/screen"; then fail "asked to set an address that is right"; fi
answer "$stub" 3 other ''
got 'gateway.other.duckdns.org other <>' "no token, the name points elsewhere"
grep -q 'Set the "current ip" of other to 203.0.113.7' "$work/screen" || fail "the address to set is not said"
}
echo 'PASS: DuckDNS: the token is optional and explained; a refusal is explained and asked again'
