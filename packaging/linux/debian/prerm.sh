#!/bin/sh
# Stop the service and revoke only the firewall rule owned by this package.
set -eu

if command -v systemctl >/dev/null 2>&1; then
	if [ "${1:-}" = "remove" ] || [ "${1:-}" = "purge" ]; then
		systemctl disable --now alreadyon-update.socket || true
		systemctl disable --now alreadyon.service || true
	fi
fi

if [ "${1:-}" = "remove" ] || [ "${1:-}" = "purge" ]; then
	/usr/libexec/alreadyon/firewall-19902 remove
	owner=/etc/alreadyon/firewall-rule-owner
	if [ -f "$owner" ]; then
		IFS=: read -r manager zone port < "$owner"
		case "$manager:$zone:$port" in
			firewalld:*:19900/tcp)
				if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state 2>/dev/null | grep -qx running; then
					firewall-cmd --permanent --zone="$zone" --remove-port=19900/tcp >/dev/null
					firewall-cmd --zone="$zone" --remove-port=19900/tcp >/dev/null
				elif command -v firewall-offline-cmd >/dev/null 2>&1; then
					firewall-offline-cmd --zone="$zone" --remove-port=19900/tcp >/dev/null
				else
					echo "Warning: could not remove the AlreadyOn firewalld rule for $zone." >&2
				fi
				;;
			ufw:19900/tcp:)
				if command -v ufw >/dev/null 2>&1; then
					ufw --force delete allow 19900/tcp >/dev/null
				fi
				;;
		esac
	fi
fi
