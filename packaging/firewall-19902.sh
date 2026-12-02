#!/bin/sh
# Track runtime and persistent firewall rules separately so existing rules survive.
set -eu

dir=/etc/alreadyon
permanent="$dir/firewall-19902-permanent"
runtime="$dir/firewall-19902-runtime"
ufw_owner="$dir/firewall-19902-ufw"

has_rule() {
	if "$@" >/dev/null; then
		return 0
	else
		status=$?
		if [ "$status" -ne 1 ]; then
			echo "Error: could not query the TCP 19902 firewall rule." >&2
			exit "$status"
		fi
		return 1
	fi
}

case "${1:-}" in
	add)
		if command -v firewall-cmd >/dev/null 2>&1; then
			if firewall-cmd --state 2>/dev/null | grep -qx running; then
				zone=$(firewall-cmd --get-default-zone)
				if ! has_rule firewall-cmd --permanent --zone="$zone" --query-port=19902/tcp; then
					firewall-cmd --permanent --zone="$zone" --add-port=19902/tcp >/dev/null
					printf '%s\n' "$zone" >> "$permanent"
				fi
				if ! has_rule firewall-cmd --zone="$zone" --query-port=19902/tcp; then
					firewall-cmd --zone="$zone" --add-port=19902/tcp >/dev/null
					printf '%s\n' "$zone" >> "$runtime"
				fi
			elif command -v firewall-offline-cmd >/dev/null 2>&1; then
				zone=$(firewall-offline-cmd --get-default-zone)
				if ! has_rule firewall-offline-cmd --zone="$zone" --query-port=19902/tcp; then
					firewall-offline-cmd --zone="$zone" --add-port=19902/tcp >/dev/null
					printf '%s\n' "$zone" >> "$permanent"
				fi
			else
				echo "Warning: firewalld is unavailable; open TCP 19902 manually." >&2
			fi
		elif command -v ufw >/dev/null 2>&1; then
			rules=$(ufw show added)
			if ! printf '%s\n' "$rules" | grep -Eq '^ufw allow 19902/tcp([[:space:]]|$)'; then
				ufw allow 19902/tcp comment 'AlreadyOn' >/dev/null
				printf '%s\n' ufw > "$ufw_owner"
			fi
		else
			echo "Warning: no supported firewalld/ufw firewall manager found; open TCP 19902 manually." >&2
		fi
		;;
	remove)
		if [ -f "$permanent" ] || [ -f "$runtime" ]; then
			if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state 2>/dev/null | grep -qx running; then
				if [ -f "$permanent" ]; then
					while IFS= read -r zone; do
						if has_rule firewall-cmd --permanent --zone="$zone" --query-port=19902/tcp; then
							firewall-cmd --permanent --zone="$zone" --remove-port=19902/tcp >/dev/null
						fi
					done < "$permanent"
				fi
				if [ -f "$runtime" ]; then
					while IFS= read -r zone; do
						if has_rule firewall-cmd --zone="$zone" --query-port=19902/tcp; then
							firewall-cmd --zone="$zone" --remove-port=19902/tcp >/dev/null
						fi
					done < "$runtime"
				fi
			elif command -v firewall-offline-cmd >/dev/null 2>&1; then
				if [ -f "$permanent" ]; then
					while IFS= read -r zone; do
						if has_rule firewall-offline-cmd --zone="$zone" --query-port=19902/tcp; then
							firewall-offline-cmd --zone="$zone" --remove-port=19902/tcp >/dev/null
						fi
					done < "$permanent"
				fi
			else
				echo "Error: cannot remove the package-owned TCP 19902 firewalld rule." >&2
				exit 1
			fi
		fi
		if [ -f "$ufw_owner" ]; then
			if ! command -v ufw >/dev/null 2>&1; then
				echo "Error: cannot remove the package-owned TCP 19902 ufw rule." >&2
				exit 1
			fi
			rules=$(ufw show added)
			if printf '%s\n' "$rules" | grep -Eq '^ufw allow 19902/tcp([[:space:]]|$)'; then
				ufw --force delete allow 19902/tcp >/dev/null
			fi
		fi
		rm -f "$permanent" "$runtime" "$ufw_owner"
		;;
	*)
		echo "Usage: $0 add|remove" >&2
		exit 2
		;;
esac
