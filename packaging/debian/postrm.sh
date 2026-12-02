#!/bin/sh
# Full removal deletes configuration, state and the dedicated system identity.
set -eu

case "${1:-}" in
	remove|purge)
		rm -rf /etc/alreadyon /var/lib/alreadyon
		if getent passwd alreadyon >/dev/null; then
			userdel alreadyon
		fi
		if getent group alreadyon >/dev/null; then
			groupdel alreadyon
		fi
		;;
esac

if command -v systemctl >/dev/null 2>&1; then
	systemctl daemon-reload || true
fi
