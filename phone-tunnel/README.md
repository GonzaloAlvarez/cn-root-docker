# phone-tunnel

The second way in to the SMS phone ([cn-sms-service/phone](https://github.com/GonzaloAlvarez/cn-sms-service/tree/main/phone)), for when it is off the tailnet.

The phone keeps an outbound `ssh -N -R 127.0.0.1:28022:127.0.0.1:8022 phonetunnel@hs.gn.al`. The account `phonetunnel` on the VPS can do one thing: listen on `127.0.0.1:28022` and have it forwarded back to the phone's own sshd. No shell, no command, no other port, no local forward, nothing on a public interface.

## Health checks

```sh
sudo ss -tln | grep 127.0.0.1:28022                        # the phone is connected
timeout 5 bash -c 'exec 3<>/dev/tcp/127.0.0.1/28022 && head -c 20 <&3'   # the phone's sshd banner
sudo journalctl -u ssh --since -1h | grep phonetunnel       # logins (also in Loki, host-journal)
sudo phone-tunnel/sshd/install.sh --check                   # effective sshd settings of the account
```

From klaus: `ssh phone-oob` (`ProxyCommand ssh -W 127.0.0.1:28022 gonzalo@hs.gn.al`).

## Files

| File | |
|---|---|
| `sshd/60-phonetunnel.conf` | the `Match User phonetunnel` block, installed to `/etc/ssh/sshd_config.match.d/` |
| `sshd/authorized_keys` | registered public keys (`client=<label>`); the installer prefixes each with `restrict,port-forwarding,permitlisten="127.0.0.1:28022"` |
| `sshd/install.sh` | idempotent installer: validates first, proves the operator's effective sshd settings are unchanged, arms a revert timer (`--disarm` after a fresh operator login); `--check` changes nothing |
| `sshd/uninstall.sh` | removes the account, its keys and its block |
| `sshd/rehearse.sh` | the whole thing against a disposable kora Debian VM, with the refusal matrix |

The fenced `Include /etc/ssh/sshd_config.match.d/*.conf` in `/etc/ssh/sshd_config` belongs to `agent/sshd/install.sh`. This installer refuses to run without it and never edits the main file; `agent/sshd/uninstall.sh` keeps the fence while this block exists.

## Changing a key

Edit `sshd/authorized_keys`, commit, then on the VPS `git pull && sudo phone-tunnel/sshd/install.sh`. Keys are read at every authentication, so no reload is needed and no timer is armed. To cut the phone off at once: `sudo rm /etc/ssh/authorized_keys.d/phonetunnel && sudo pkill -u phonetunnel`.

## Verified

- 2026-12-15, kora Debian 12 (OpenSSH 9.2): `phone-tunnel/sshd/rehearse.sh` 37/37, `agent/sshd/rehearse.sh` 27/27.
- 2026-12-15, VPS: installed, operator login confirmed, timer disarmed, agent pinhole still passes `outline-memory check`; the phone was reached through the tunnel while Tailscale was deliberately disconnected on it.
