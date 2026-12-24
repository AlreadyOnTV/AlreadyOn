# The package payload is staged once so native package formats remain identical.
%global debug_package %{nil}

Name:           alreadyon
Version:        %{package_version}
Release:        %{package_release}%{?dist}
Summary:        Personal media channel server
License:        GPL-3.0-only
URL:            https://github.com/AlreadyOnTV/AlreadyOn
BuildArch:      %{package_arch}
Requires:       ca-certificates
Requires:       systemd
Requires:       shadow-utils
Recommends:     ffmpeg-free

%description
AlreadyOn schedules a server owner's media library into channels with a
program guide and continuous playback. This package installs a non-root
systemd service, web interface, API definition and administrative commands.

%prep

%build

%install
rm -rf %{buildroot}
mkdir -p %{buildroot}
cp -a %{package_root}/. %{buildroot}/

%pre
if ! getent group alreadyon >/dev/null; then
    groupadd --system alreadyon
fi
if ! getent passwd alreadyon >/dev/null; then
    useradd --system --gid alreadyon --home-dir /var/lib/alreadyon \
        --no-create-home --shell /sbin/nologin alreadyon
fi
for group in render video; do
    getent group "$group" >/dev/null 2>&1 || continue
    usermod -a -G "$group" alreadyon
done

%post
install -d -m 0700 -o alreadyon -g alreadyon /var/lib/alreadyon
install -d -m 0750 -o root -g root /etc/alreadyon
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
/usr/libexec/alreadyon/firewall-19902 add || exit $?
systemctl daemon-reload
systemctl enable --now alreadyon.service

%preun
if [ "$1" -eq 0 ]; then
    # The opt-in socket must stop before its package files are removed.
    systemctl disable --now alreadyon-update.socket || true
    systemctl disable --now alreadyon.service
    /usr/libexec/alreadyon/firewall-19902 remove || exit $?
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

%postun
systemctl daemon-reload
if [ "$1" -ge 1 ]; then
    systemctl try-restart alreadyon.service
else
    rm -rf /etc/alreadyon /var/lib/alreadyon
    if getent passwd alreadyon >/dev/null; then
        userdel alreadyon
    fi
    if getent group alreadyon >/dev/null; then
        groupdel alreadyon
    fi
fi

%files
%defattr(-,root,root,-)
%license /usr/share/doc/alreadyon/LICENSE
/usr/bin/alreadyon-server
/usr/bin/alreadyon-access-key
/usr/bin/alreadyon-clear-browser-sessions
/usr/bin/alreadyon-reset-password
/usr/bin/alreadyon-tls
/usr/share/alreadyon
/usr/libexec/alreadyon/firewall-19902
/usr/lib/systemd/system/alreadyon.service
/usr/lib/systemd/system/alreadyon-update.service
/usr/lib/systemd/system/alreadyon-update.socket
%dir /var/lib/alreadyon
%config(noreplace) /etc/alreadyon/alreadyon.env
