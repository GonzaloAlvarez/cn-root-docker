#!/usr/bin/env bash
# cn-root-docker/phone-tunnel/sshd/rehearse.sh — rehearsal of the phonetunnel
# sshd account against a DISPOSABLE kora VM (never a real fleet host).
#
#   KORA_HOME=/tmp/kora-phonetunnel kora new debian     # Debian 12 = the VPS's OpenSSH 9.2
#   KORA_HOME=/tmp/kora-phonetunnel phone-tunnel/sshd/rehearse.sh
#
# What it proves: the agent pinhole installs first and keeps working; the
# phonetunnel installer refuses without the shared Include, converges, is
# idempotent and leaves the operator's effective sshd settings alone; the
# account can ONLY listen on 127.0.0.1:28022 and have it forwarded; nothing is
# reachable from outside on that port; removing either block leaves the other
# one working.
set -euo pipefail
cd "$(dirname "$0")"
: "${KORA_HOME:?set KORA_HOME to the isolated kora home holding the rehearsal VM}"
AGENT_DIR=../../agent/sshd
WORK=$(mktemp -d)
STUB_PORT=18022   # stands in for the phone's sshd on the machine running this script
mkdir -p "$WORK/www"; echo phone-side > "$WORK/www/index.html"
python3 -m http.server "$STUB_PORT" --bind 127.0.0.1 --directory "$WORK/www" >/dev/null 2>&1 &
STUB_PID=$!
trap 'kill "$STUB_PID" 2>/dev/null || true; rm -rf "$WORK"' EXIT
PASS=0; FAIL=0
ok()   { printf '  \033[1;32m✓\033[0m %s\n' "$*"; PASS=$((PASS+1)); }
bad()  { printf '  \033[1;31m✗\033[0m %s\n' "$*"; FAIL=$((FAIL+1)); }
log()  { printf '\n\033[1;36m[rehearse]\033[0m %s\n' "$*"; }
check() { local label="$1" want="$2" got="$3"; if [[ "$got" == "$want" ]]; then ok "$label → $got"; else bad "$label → '$got' (expected '$want')"; fi; }
last() { tail -1 | tr -d '\r'; }

SSH_TARGET=$(kora status | awk '/^ssh:/{print $2}')
VM_USER=${SSH_TARGET%%@*}; VM_IP=${SSH_TARGET#*@}; VM_IP=${VM_IP%%:*}
[[ -n "$VM_USER" && -n "$VM_IP" ]] || { echo "no running kora VM (kora status)"; exit 1; }
log "VM ${VM_USER}@${VM_IP} · $(kora cmd '/usr/sbin/sshd -V 2>&1 | head -1' | last)"

ssh-keygen -q -t ed25519 -N '' -f "$WORK/phone" -C client=rehearsal-phone
ssh-keygen -q -t ed25519 -N '' -f "$WORK/agent" -C client=rehearsal-agent
ssh-keygen -q -t rsa -b 2048 -N '' -f "$WORK/rsa" -C client=rehearsal-rsa
mkdir -p "$WORK/pt" "$WORK/ag"
cp 60-phonetunnel.conf install.sh uninstall.sh "$WORK/pt/"
{ cat authorized_keys; awk '{print $1, $2, "client=rehearsal-phone"}' "$WORK/phone.pub"; } >"$WORK/pt/authorized_keys"
cp "$AGENT_DIR/50-agent.conf" "$AGENT_DIR/install.sh" "$AGENT_DIR/uninstall.sh" "$WORK/ag/"
awk '{print $1, $2, "client=rehearsal-agent"}' "$WORK/agent.pub" >"$WORK/ag/authorized_keys"
kora cmd 'rm -rf /tmp/pt /tmp/ag && mkdir -p /tmp/pt /tmp/ag && sudo cp /etc/ssh/sshd_config /tmp/sshd_config.orig' >/dev/null
for f in 60-phonetunnel.conf install.sh uninstall.sh authorized_keys; do kora copy "$WORK/pt/$f" "vm:/tmp/pt/$f" >/dev/null; done
for f in 50-agent.conf install.sh uninstall.sh authorized_keys; do kora copy "$WORK/ag/$f" "vm:/tmp/ag/$f" >/dev/null; done
kora cmd 'chmod +x /tmp/pt/*.sh /tmp/ag/*.sh; (nohup python3 -m http.server 8093 --bind 127.0.0.1 >/tmp/stub.log 2>&1 &); sleep 1' >/dev/null

S=(-o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o IdentitiesOnly=yes)
PT=(-l phonetunnel "$VM_IP")
fails() { if "$@" >/dev/null 2>&1; then echo ok; else echo fail; fi; }
# what the VM's loopback port answers (this is where the operator's jump lands)
vm_http() { kora cmd "curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://127.0.0.1:$1/ || true" | last; }

log "refuses to run before the shared Include exists"
OUT=$(kora cmd "cd /tmp/pt && sudo OPERATOR_USER=${VM_USER} ./install.sh --no-timer" 2>&1 || true)
grep -q "run agent/sshd/install.sh first" <<<"$OUT" && ok "refused: Include missing" || { echo "$OUT" | tail -4; bad "did not refuse"; }
check "nothing was created" gone "$(kora cmd 'id phonetunnel >/dev/null 2>&1 && echo present || echo gone' | last)"

log "agent pinhole first (owns the Include fence)"
kora cmd "cd /tmp/ag && sudo OPERATOR_USER=${VM_USER} ./install.sh --no-timer" >/dev/null 2>&1 && ok "agent install" || bad "agent install failed"

MAIN_BEFORE=$(kora cmd 'sudo sha256sum /etc/ssh/sshd_config | cut -c1-64' | last)
log "phonetunnel install (first run: arms its own revert timer)"
OUT=$(kora cmd "cd /tmp/pt && sudo OPERATOR_USER=${VM_USER} ./install.sh" 2>&1) || { echo "$OUT"; bad "install.sh failed"; }
echo "$OUT" | sed 's/^/    /' | tail -22
grep -q 'revert timer armed' <<<"$OUT" && ok "revert timer armed" || bad "revert timer not armed"
check "main sshd_config untouched by the phonetunnel installer" "$MAIN_BEFORE" "$(kora cmd 'sudo sha256sum /etc/ssh/sshd_config | cut -c1-64' | last)"
check "fresh operator login during the window" OK "$(kora cmd 'echo OK' 2>/dev/null | last)"
kora cmd 'sudo /tmp/pt/install.sh --disarm' >/dev/null 2>&1 || true
check "timer gone after --disarm" none "$(kora cmd 'systemctl list-timers --all 2>/dev/null | grep -c sshd-phonetunnel-revert || true' | last | sed 's/^0$/none/')"

log "positive: the one allowed reverse forward"
ssh "${S[@]}" -i "$WORK/phone" -N -f -M -S "$WORK/ctl" -o ExitOnForwardFailure=yes -R 127.0.0.1:28022:127.0.0.1:${STUB_PORT} "${PT[@]}" 2>/dev/null && ok "tunnel established" || bad "tunnel failed"
check "VM loopback :28022 reaches the phone side through the tunnel" 200 "$(vm_http 28022)"
check "not reachable from outside on :28022" fail "$(fails nc -z -G 4 "$VM_IP" 28022)"
check "listener is loopback only" 1 "$(kora cmd "sudo ss -tln | grep -c '127.0.0.1:28022' || true" | last)"
ssh -S "$WORK/ctl" -O exit "${PT[@]}" 2>/dev/null || true

log "negative matrix"
check "shell"                                   fail "$(fails ssh "${S[@]}" -i "$WORK/phone" "${PT[@]}")"
check "command"                                 fail "$(fails ssh "${S[@]}" -i "$WORK/phone" "${PT[@]}" true)"
check "pty (-tt)"                               fail "$(fails ssh "${S[@]}" -tt -i "$WORK/phone" "${PT[@]}")"
check "sftp"                                    fail "$(fails timeout 20 sftp "${S[@]}" -i "$WORK/phone" -b /dev/null "phonetunnel@${VM_IP}")"
R=(ssh "${S[@]}" -i "$WORK/phone" -N -o ExitOnForwardFailure=yes)
check "-R with a bare port (sent as localhost)" fail "$(fails timeout 15 "${R[@]}" -R 28022:127.0.0.1:${STUB_PORT} "${PT[@]}")"
check "-R on 0.0.0.0:28022"                     fail "$(fails timeout 15 "${R[@]}" -R 0.0.0.0:28022:127.0.0.1:${STUB_PORT} "${PT[@]}")"
check "-R on another port"                      fail "$(fails timeout 15 "${R[@]}" -R 127.0.0.1:28023:127.0.0.1:${STUB_PORT} "${PT[@]}")"
check "-R of a unix socket"                     fail "$(fails timeout 15 "${R[@]}" -R /tmp/x.sock:127.0.0.1:${STUB_PORT} "${PT[@]}")"
check "-L local forward" 000 "$(ssh "${S[@]}" -i "$WORK/phone" -N -f -M -S "$WORK/ctl2" -L 127.0.0.1:18094:127.0.0.1:8093 "${PT[@]}" 2>/dev/null; rc=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://127.0.0.1:18094/ || true); ssh -S "$WORK/ctl2" -O exit "${PT[@]}" 2>/dev/null || true; echo "${rc:-000}")"
check "-D SOCKS" 000 "$(ssh "${S[@]}" -i "$WORK/phone" -N -f -M -S "$WORK/ctl3" -D 127.0.0.1:18096 "${PT[@]}" 2>/dev/null; rc=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 --socks5 127.0.0.1:18096 http://127.0.0.1:8093/ || true); ssh -S "$WORK/ctl3" -O exit "${PT[@]}" 2>/dev/null || true; echo "${rc:-000}")"
check "tun (-w)"                                fail "$(fails timeout 15 "${R[@]}" -w 0:0 "${PT[@]}")"
check "RSA key"                                 fail "$(fails ssh "${S[@]}" -i "$WORK/rsa" "${PT[@]}" true)"
check "the agent's key on the phone account"    fail "$(fails timeout 15 "${R[@]}" -i "$WORK/agent" -R 127.0.0.1:28022:127.0.0.1:${STUB_PORT} "${PT[@]}")"
check "password auth offered"                   fail "$(fails ssh "${S[@]}" -o PreferredAuthentications=password -o PubkeyAuthentication=no "${PT[@]}" true)"
check "operator still normal"                   OK   "$(kora cmd 'echo OK' 2>/dev/null | last)"

log "the agent pinhole is unaffected"
ssh "${S[@]}" -i "$WORK/agent" -N -f -M -S "$WORK/ctl4" -o ExitOnForwardFailure=yes -L 127.0.0.1:18093:127.0.0.1:8093 -l agent "$VM_IP" 2>/dev/null && ok "agent tunnel established" || bad "agent tunnel failed"
check "agent forward still answers" 200 "$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://127.0.0.1:18093/ || echo 000)"
ssh -S "$WORK/ctl4" -O exit -l agent "$VM_IP" 2>/dev/null || true
check "the agent account cannot reverse-forward" fail "$(fails timeout 15 ssh "${S[@]}" -i "$WORK/agent" -N -o ExitOnForwardFailure=yes -R 127.0.0.1:28022:127.0.0.1:${STUB_PORT} -l agent "$VM_IP")"

log "idempotence"
OUT2=$(kora cmd "cd /tmp/pt && sudo OPERATOR_USER=${VM_USER} ./install.sh" 2>&1)
grep -q 'nothing to do' <<<"$OUT2" && ! grep -q 'revert timer armed' <<<"$OUT2" && ok "second run: no changes, no timer, no reload" || { echo "$OUT2" | tail -5; bad "second run not idempotent"; }
OUT3=$(kora cmd "cd /tmp/pt && sudo OPERATOR_USER=${VM_USER} ./install.sh --check" 2>&1)
grep -q 'permitlisten 127.0.0.1:28022' <<<"$OUT3" && grep -q 'gatewayports no' <<<"$OUT3" && ok "--check prints the effective settings" || bad "--check output unexpected"

log "removing one block leaves the other working"
kora cmd "cd /tmp/ag && sudo OPERATOR_USER=${VM_USER} ./uninstall.sh --no-timer" >/dev/null 2>&1 || bad "agent uninstall failed"
check "Include kept while the phone block exists" present "$(kora cmd 'grep -q "sshd_config.match.d" /etc/ssh/sshd_config && echo present || echo gone' | last)"
ssh "${S[@]}" -i "$WORK/phone" -N -f -M -S "$WORK/ctl5" -o ExitOnForwardFailure=yes -R 127.0.0.1:28022:127.0.0.1:${STUB_PORT} "${PT[@]}" 2>/dev/null && ok "phone tunnel still works without the agent block" || bad "phone tunnel broken by the agent uninstall"
ssh -S "$WORK/ctl5" -O exit "${PT[@]}" 2>/dev/null || true
kora cmd "cd /tmp/pt && sudo OPERATOR_USER=${VM_USER} ./uninstall.sh" >/dev/null 2>&1 || bad "phonetunnel uninstall failed"
check "phonetunnel user gone"   gone "$(kora cmd 'id phonetunnel >/dev/null 2>&1 && echo present || echo gone' | last)"
check "phonetunnel drop-in gone" gone "$(kora cmd 'test -e /etc/ssh/sshd_config.match.d/60-phonetunnel.conf && echo present || echo gone' | last)"
check "phone key no longer accepted" fail "$(fails timeout 15 "${R[@]}" -R 127.0.0.1:28022:127.0.0.1:${STUB_PORT} "${PT[@]}")"
check "operator still normal after uninstall" OK "$(kora cmd 'echo OK' 2>/dev/null | last)"

echo; echo "  PASS ${PASS}  FAIL ${FAIL}"; [[ $FAIL -eq 0 ]]
