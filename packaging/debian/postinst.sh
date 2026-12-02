#!/bin/sh
# Debian installation keeps existing state and only manages service identity.
set -eu

if ! getent group alreadyon >/dev/null; then
	addgroup --system alreadyon
fi
if ! getent passwd alreadyon >/dev/null; then
	adduser --system --ingroup alreadyon --home /var/lib/alreadyon \
		--no-create-home --shell /usr/sbin/nologin alreadyon
fi

for group in render video; do
	getent group "$group" >/dev/null 2>&1 || continue
	usermod -a -G "$group" alreadyon
done

install -d -m 0700 -o alreadyon -g alreadyon /var/lib/alreadyon
install -d -m 0750 -o root -g root /etc/alreadyon

# Claim the firewall rule only when the administrator had not already opened
# this port. A later uninstall must not remove independently managed access.
if command -v firewall-cmd >/dev/null 2>&1; then
	if firewall-cmd --state 2>/dev/null | grep -qx running; then
		zone=$(firewall-cmd --get-default-zone)
		if ! firewall-cmd --permanent --zone="$zone" --query-port=19900/tcp >/dev/null; then
			firewall-cmd --permanent --zone="$zone" --add-port=19900/tcp >/dev/null
			printf 'firewalld:%s:19900/tcp\n' "$zone" > /etc/alreadyon/firewall-rule-owner
		fi
		if ! firewall-cmd --zone="$zone" --query-port=19900/tcp >/dev/null; then
			firewall-cmd --zone="$zone" --add-port=19900/tcp >/dev/null
		fi
	elif command -v firewall-offline-cmd >/dev/null 2>&1; then
		zone=$(firewall-offline-cmd --get-default-zone)
		if ! firewall-offline-cmd --zone="$zone" --query-port=19900/tcp >/dev/null; then
			firewall-offline-cmd --zone="$zone" --add-port=19900/tcp >/dev/null
			printf 'firewalld:%s:19900/tcp\n' "$zone" > /etc/alreadyon/firewall-rule-owner
		fi
	else
		echo "Warning: firewalld is installed but unavailable; open TCP 19900 manually." >&2
	fi
elif command -v ufw >/dev/null 2>&1; then
	if ! ufw status 2>/dev/null | grep -Eq '(^|[[:space:]])19900/tcp[[:space:]]+ALLOW'; then
		ufw allow 19900/tcp comment 'AlreadyOn' >/dev/null
		printf 'ufw:19900/tcp\n' > /etc/alreadyon/firewall-rule-owner
	fi
else
	echo "Warning: no supported firewalld/ufw firewall manager found; open TCP 19900 manually." >&2
fi

/usr/libexec/alreadyon/firewall-19902 add

systemctl daemon-reload
systemctl enable alreadyon.service
if systemctl is-active --quiet alreadyon.service; then
	systemctl restart alreadyon.service
else
	systemctl start alreadyon.service
fi
