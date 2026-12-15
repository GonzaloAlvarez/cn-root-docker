#!/usr/bin/env bash
# cn-root-docker/phone-tunnel/sshd/install.sh — install or refresh the
# reverse-forward-only `phonetunnel` sshd account on the VPS. Idempotent.
# Run as root from /opt/cloudnet:
#
#   sudo phone-tunnel/sshd/install.sh              # install/refresh; arms a revert timer if the drop-in changed
#   sudo phone-tunnel/sshd/install.sh --disarm     # stop the revert timer after a NEW operator login succeeded
#   sudo phone-tunnel/sshd/install.sh --check      # validate + print effective settings, change nothing
#   sudo phone-tunnel/sshd/install.sh --no-timer   # VM/test use only
#
# What it installs:
#   * system user `phonetunnel` (nologin, no home, password locked)
#   * /etc/ssh/authorized_keys.d/phonetunnel  root:root 0644, every key prefixed
#     with restrict,port-forwarding,permitlisten="127.0.0.1:28022"
#   * /etc/ssh/sshd_config.match.d/60-phonetunnel.conf
#
# It never edits /etc/ssh/sshd_config. The fenced Include of
# sshd_config.match.d/*.conf belongs to agent/sshd/install.sh, which must have
# run first; this script refuses otherwise. It keeps that installer's safety
# steps for its own change: the candidate configuration is validated before
# anything is installed, the operator's effective settings must be identical
# before and after, and a transient systemd timer (its own unit, so it cannot
# cancel the agent installer's) removes the drop-in again unless --disarm is
# run after a fresh operator login.
set -euo pipefail
cd "$(dirname "$0")"

ACCOUNT=phonetunnel
OPERATOR="${OPERATOR_USER:-${SUDO_USER:-gonzalo}}"
LISTEN="127.0.0.1:28022"
KEY_OPTS="restrict,port-forwarding,permitlisten=\"${LISTEN}\""
KEYS_SRC="./authorized_keys"
DROPIN_SRC="./60-phonetunnel.conf"
KEYS_DIR=/etc/ssh/authorized_keys.d
KEYS_DST="${KEYS_DIR}/${ACCOUNT}"
MATCH_DIR=/etc/ssh/sshd_config.match.d
DROPIN_DST="${MATCH_DIR}/60-phonetunnel.conf"
SSHD_CONFIG=/etc/ssh/sshd_config
INCLUDE_LINE="Include ${MATCH_DIR}/*.conf"
REVERT_UNIT=sshd-phonetunnel-revert
TIMER_MINUTES="${TIMER_MINUTES:-10}"
SSH_UNIT="${SSH_UNIT:-ssh}"
PROBE_HOST=hs.gn.al
PROBE_ADDR=203.0.113.1

MODE=install
ARM_TIMER=1
for a in "$@"; do
  case "$a" in
    --disarm)   MODE=disarm ;;
    --check)    MODE=check ;;
    --no-timer) ARM_TIMER=0 ;;
    -h|--help)  sed -n '2,24p' "$0"; exit 0 ;;
    *) echo "unknown arg: $a" >&2; exit 2 ;;
  esac
done

log()  { printf '\033[1;36m[phonetunnel-sshd]\033[0m %s\n' "$*"; }
ok()   { printf '  \033[1;32m✓\033[0m %s\n' "$*"; }
chg()  { printf '  \033[1;33m+\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[FAIL]\033[0m %s\n' "$*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die "run as root (sudo)"
command -v sshd >/dev/null || die "sshd not found"

if [[ $MODE == disarm ]]; then
  if systemctl is-active --quiet "${REVERT_UNIT}.timer" 2>/dev/null; then
    systemctl stop "${REVERT_UNIT}.timer"
    systemctl stop "${REVERT_UNIT}.service" 2>/dev/null || true
    ok "revert timer disarmed"
  else
    ok "no revert timer armed (nothing to disarm)"
  fi
  exit 0
fi

sshd_effective() { sshd -T -C "user=$1,host=${PROBE_HOST},addr=${PROBE_ADDR}" 2>/dev/null | sort; }

# ── 0. guards ──────────────────────────────────────────────────────────────
log "guards (operator user ${OPERATOR})"
id "$OPERATOR" >/dev/null 2>&1 || die "operator user '${OPERATOR}' does not exist (set OPERATOR_USER)"
[[ -f "$KEYS_SRC" && -f "$DROPIN_SRC" ]] || die "missing ${KEYS_SRC} or ${DROPIN_SRC}"
grep -q "^Match User ${ACCOUNT}\$" "$DROPIN_SRC" || die "${DROPIN_SRC} does not contain 'Match User ${ACCOUNT}'"
grep -qxF "$INCLUDE_LINE" "$SSHD_CONFIG" || die "'${INCLUDE_LINE}' is not in ${SSHD_CONFIG}: run agent/sshd/install.sh first (this script never edits the main file)"
[[ -L "$KEYS_DIR" || -L "$MATCH_DIR" ]] && die "${KEYS_DIR} or ${MATCH_DIR} is a symlink — refusing"
if grep -rniE "^[[:space:]]*Match[[:space:]].*\b${ACCOUNT}\b" "$SSHD_CONFIG" /etc/ssh/sshd_config.d/ "$MATCH_DIR" 2>/dev/null | grep -v "$DROPIN_DST" >/dev/null; then
  die "another 'Match' mentioning '${ACCOUNT}' exists — resolve by hand first"
fi
ok "Include present, no conflicting Match blocks for ${ACCOUNT}"

RENDERED=$(mktemp); CANDIDATE=$(mktemp); trap 'rm -f "$RENDERED" "$CANDIDATE"' EXIT
NKEYS=0
while IFS= read -r line || [[ -n "$line" ]]; do
  [[ -z "${line// /}" || "$line" =~ ^[[:space:]]*# ]] && continue
  read -r ktype kblob kcomment <<<"$line"
  [[ "$ktype" == "ssh-ed25519" ]] || die "only ssh-ed25519 keys are accepted: ${line:0:40}…"
  fp=$(printf '%s %s\n' "$ktype" "$kblob" | ssh-keygen -lf /dev/stdin 2>/dev/null | awk '{print $2}') || die "key does not parse: ${line:0:40}…"
  [[ -n "$fp" ]] || die "key does not parse: ${line:0:40}…"
  [[ "$kcomment" =~ (^|[[:space:]])client=[A-Za-z0-9._-]+ ]] || die "key ${fp} lacks a 'client=<label>' comment"
  printf '%s %s %s %s\n' "$KEY_OPTS" "$ktype" "$kblob" "$kcomment" >>"$RENDERED"
  NKEYS=$((NKEYS+1))
done <"$KEYS_SRC"
ok "${NKEYS} registered key(s) validated"

if [[ $MODE == check ]]; then
  log "check mode — effective settings for ${ACCOUNT} (if the block is installed)"
  sshd -t && ok "sshd -t passes"
  sshd_effective "$ACCOUNT" | grep -E '^(permitlisten|permitopen|allowtcpforwarding|gatewayports|maxsessions|permittty|allowstreamlocalforwarding|authorizedkeysfile|pubkeyacceptedalgorithms|forcecommand|allowagentforwarding|x11forwarding|permittunnel) ' || true
  exit 0
fi

# The whole configuration with the new block appended must parse before anything is touched.
{ cat "$SSHD_CONFIG"; echo; cat "$DROPIN_SRC"; } >"$CANDIDATE"
[[ -f "$DROPIN_DST" ]] || sshd -t -f "$CANDIDATE" || die "configuration with the new block failed 'sshd -t' — nothing installed"

BEFORE=$(sshd_effective "$OPERATOR")
[[ -n "$BEFORE" ]] || die "could not read effective config for ${OPERATOR}"

log "account"
if id "$ACCOUNT" >/dev/null 2>&1; then
  ok "user ${ACCOUNT} exists (uid $(id -u "$ACCOUNT"), shell $(getent passwd "$ACCOUNT" | cut -d: -f7))"
else
  useradd --system -M --home-dir /nonexistent --shell /usr/sbin/nologin \
          --comment "SMS phone - reverse tunnel only" "$ACCOUNT"
  chg "user ${ACCOUNT} created (system, nologin, no home)"
fi

log "authorized keys → ${KEYS_DST}"
install -d -m 0755 -o root -g root "$KEYS_DIR"
KEYS_CHANGED=0
if [[ -f "$KEYS_DST" ]] && cmp -s "$RENDERED" "$KEYS_DST"; then
  ok "unchanged (${NKEYS} key(s))"
else
  install -m 0644 -o root -g root "$RENDERED" "$KEYS_DST"
  KEYS_CHANGED=1
  chg "written (${NKEYS} key(s), root:root 0644)"
fi

log "match block → ${DROPIN_DST}"
CONFIG_CHANGED=0
if [[ -f "$DROPIN_DST" ]] && cmp -s "$DROPIN_SRC" "$DROPIN_DST"; then
  ok "unchanged"
else
  STAMP=$(date +%s)
  BACKUP_DIR="/etc/ssh/phonetunnel-backup.${STAMP}"
  install -d -m 0700 "$BACKUP_DIR"
  [[ -f "$DROPIN_DST" ]] && cp -a "$DROPIN_DST" "${BACKUP_DIR}/60-phonetunnel.conf.prev"
  cat >"${BACKUP_DIR}/restore.sh" <<RESTORE
#!/bin/sh
# Puts the phonetunnel drop-in back to what it was before install.sh ran at ${STAMP}.
set -e
if [ -f "${BACKUP_DIR}/60-phonetunnel.conf.prev" ]; then
  cp -a "${BACKUP_DIR}/60-phonetunnel.conf.prev" "${DROPIN_DST}"
else
  rm -f "${DROPIN_DST}"
fi
/usr/sbin/sshd -t
systemctl restart ${SSH_UNIT}
logger -t phonetunnel "sshd drop-in REVERTED from ${BACKUP_DIR}"
echo "reverted from ${BACKUP_DIR}"
RESTORE
  chmod 0700 "${BACKUP_DIR}/restore.sh"
  install -m 0644 -o root -g root "$DROPIN_SRC" "$DROPIN_DST"
  CONFIG_CHANGED=1
  chg "installed (backup + restore script at ${BACKUP_DIR})"

  sshd -t || { "${BACKUP_DIR}/restore.sh"; die "sshd -t failed after install — reverted"; }
  AFTER=$(sshd_effective "$OPERATOR")
  if ! diff <(echo "$BEFORE") <(echo "$AFTER") >/dev/null; then
    diff <(echo "$BEFORE") <(echo "$AFTER") || true
    "${BACKUP_DIR}/restore.sh"
    die "effective sshd settings for ${OPERATOR} CHANGED — reverted"
  fi
  ok "operator '${OPERATOR}' effective settings identical before/after"
  if [[ $ARM_TIMER -eq 1 ]]; then
    systemctl stop "${REVERT_UNIT}.timer" "${REVERT_UNIT}.service" 2>/dev/null || true
    systemd-run --on-active="${TIMER_MINUTES}min" --unit="$REVERT_UNIT" \
      --description="revert phonetunnel sshd drop-in (${BACKUP_DIR})" "${BACKUP_DIR}/restore.sh" >/dev/null
    chg "revert timer armed: ${TIMER_MINUTES} min (unit ${REVERT_UNIT}.timer)"
  fi
  systemctl reload "$SSH_UNIT"
  chg "sshd reloaded"
fi

log "effective settings for ${ACCOUNT}"
EFF=$(sshd_effective "$ACCOUNT")
assert() {
  local got; got=$(grep -E "^$1 " <<<"$EFF" | cut -d' ' -f2- || true)
  if [[ "$got" == "$2" ]]; then ok "$1 $got"; else die "expected '$1 $2', got '$1 ${got:-<unset>}'"; fi
}
assert allowtcpforwarding remote
assert permitlisten "$LISTEN"
assert permitopen none
assert gatewayports no
assert maxsessions 0
assert permittty no
assert allowstreamlocalforwarding no
assert allowagentforwarding no
assert x11forwarding no
assert permittunnel no
assert forcecommand /bin/false
assert pubkeyacceptedalgorithms ssh-ed25519
assert authorizedkeysfile "${KEYS_DIR}/%u"

echo
if [[ $CONFIG_CHANGED -eq 1 && $ARM_TIMER -eq 1 ]]; then
  cat <<MSG
================================================================================
  The phonetunnel drop-in changed. A revert timer removes it again in
  ${TIMER_MINUTES} minutes unless you disarm it.
  1. From a NEW terminal, confirm you can still log in:
       ssh -o IdentitiesOnly=yes -i ~/.ssh/gonzalo_main_private_key.pem ${OPERATOR}@${PROBE_HOST} 'echo OK'
  2. If (and only if) that printed OK:
       sudo $(pwd)/install.sh --disarm
================================================================================
MSG
elif [[ $CONFIG_CHANGED -eq 1 ]]; then
  echo "  drop-in changed; NO revert timer armed (--no-timer)."
elif [[ $KEYS_CHANGED -eq 1 ]]; then
  echo "  key file updated; no sshd reload needed (keys are read per authentication)."
else
  echo "  nothing to do — already installed and up to date."
fi
