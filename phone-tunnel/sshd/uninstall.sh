#!/usr/bin/env bash
# cn-root-docker/phone-tunnel/sshd/uninstall.sh — remove the phonetunnel account,
# its keys and its drop-in. Leaves /etc/ssh/sshd_config and the shared Include
# fence alone (they belong to agent/sshd).
#   sudo phone-tunnel/sshd/uninstall.sh [--keep-user]
set -euo pipefail
ACCOUNT=phonetunnel
OPERATOR="${OPERATOR_USER:-${SUDO_USER:-gonzalo}}"
KEYS_DST=/etc/ssh/authorized_keys.d/${ACCOUNT}
DROPIN_DST=/etc/ssh/sshd_config.match.d/60-phonetunnel.conf
SSH_UNIT="${SSH_UNIT:-ssh}"
KEEP_USER=0; [[ "${1:-}" == --keep-user ]] && KEEP_USER=1
[[ $EUID -eq 0 ]] || { echo "run as root (sudo)" >&2; exit 1; }
sshd_effective() { sshd -T -C "user=$1,host=hs.gn.al,addr=203.0.113.1" 2>/dev/null | sort; }

rm -f "$KEYS_DST" && echo "  - keys removed"
if id "$ACCOUNT" >/dev/null 2>&1; then pkill -u "$ACCOUNT" 2>/dev/null && echo "  - live tunnel closed" || true; fi
BEFORE=$(sshd_effective "$OPERATOR")
if [[ -f "$DROPIN_DST" ]]; then
  SAVED=$(mktemp); cp -a "$DROPIN_DST" "$SAVED"
  rm -f "$DROPIN_DST"
  if ! sshd -t || ! diff <(echo "$BEFORE") <(sshd_effective "$OPERATOR") >/dev/null; then
    cp -a "$SAVED" "$DROPIN_DST"; rm -f "$SAVED"
    echo "[FAIL] sshd check failed or operator settings changed — drop-in restored" >&2; exit 1
  fi
  rm -f "$SAVED"
  systemctl reload "$SSH_UNIT"; echo "  - drop-in removed, sshd reloaded"
fi
if [[ $KEEP_USER -eq 0 ]] && id "$ACCOUNT" >/dev/null 2>&1; then userdel "$ACCOUNT"; echo "  - user ${ACCOUNT} removed"; fi
echo "  done"
