# Windows server

[![AlreadyOn](../web/public/branding/header-doc.svg)](../README.md)

Installers ship in Nightly releases from 26.12.04, validated on Windows 11 x64. The installer enforces Windows 10 build 18362 or later; other editions need acceptance testing. It bundles the server, web UI and source-built FFmpeg 9.1, with no prerequisite installations. Installers are currently unsigned; Windows may warn or organizational policies may block them. See [platforms](PLATFORMS.md) and [release gates](WINDOWS_RELEASES.md).

## Install

Run `AlreadyOn-<version>-windows-x64.exe` as an administrator. For a silent install, add `/S` and optionally `/D=C:\path`. The installer:

- installs programs in `Program Files\AlreadyOn` and library data in `%ProgramData%\AlreadyOn`, which only the service, SYSTEM and Administrators can access
- registers the delayed-start `AlreadyOn` service, running as the virtual account `NT SERVICE\AlreadyOn`; SCM recovery restarts it after failures and after in-app restarts
- allows inbound TCP 19900 (HTTPS) and 19902 (ACME HTTP-01) for the server on all network profiles

Open `https://SERVER_IP:19900`. The first visit creates the owner account. Logs are written to `%ProgramData%\AlreadyOn\logs\alreadyon.log`.

The service account can read only folders that standard users can read. To grant access to a media folder elsewhere, run:

```powershell
icacls 'D:\Media' /grant 'NT SERVICE\AlreadyOn:(OI)(CI)RX'
```

To change the port, set a service environment value, update the firewall rule, then restart the service:

```powershell
Set-ItemProperty HKLM:\SYSTEM\CurrentControlSet\Services\AlreadyOn -Name Environment -Type MultiString -Value 'ALREADYON_WEB_PORT=19950'
Restart-Service AlreadyOn
```

From an elevated prompt, administrative commands use the installed executable. Available commands are `access-key`, `clear-browser-sessions`, `reset-password` and `tls`:

```powershell
& 'C:\Program Files\AlreadyOn\alreadyon-server.exe' reset-password
```

Uninstall from Settings > Apps. Library data is kept unless you choose to delete it; silent uninstalls always keep it.

To enable **Update Now** in the guide or schedule automatic upgrades, see [Windows native updates](SERVER_UPDATES.md#enable-installation-on-windows).

Hardware encoding is not used on Windows yet; transcoding uses the CPU.

Metrics use Windows vocabulary: CPU Utilization, Memory In use/Available, network Receive/Send and physical-disk Read/Write speed. CPU reports busy processor time, not Task Manager's frequency-adjusted utility. Linux load/pressure and container-mount counters are hidden. Missing counters remain unavailable.

## Build

Build on Linux with the [toolchain](TOOLCHAIN.md) Go and Node versions and NSIS 3 (`nsis` on Ubuntu, `mingw32-nsis` on Fedora):

```sh
make package-windows
```

Run `make windows-media` first to build paired binaries/sources in `dist/windows-media`. Then `scripts/package-windows.py stage` creates `dist/windows/AlreadyOn`; `installer` adds the EXE, source archive and provenance manifest. Recipe and payload checksums are verified. License notices ship in `licenses\`; corresponding sources accompany the published installer.

## Development VM

[`scripts/windows/dev-vm.sh`](../scripts/windows/dev-vm.sh) runs an unattended Windows 11 install in a local libvirt/KVM VM, using a Windows ISO you supply. The VM is on libvirt's NAT network, so only the host can reach it. Provisioning enables key-only SSH and opens SSH, ping and the AlreadyOn ports to the host only. Generated credentials stay in ignored `.private/windows-vm/`.

```sh
scripts/windows/dev-vm.sh create --iso ~/Downloads/Win11.iso
scripts/windows/dev-vm.sh wait-ready
python3 scripts/package-windows.py stage --prebuilt   # or without --prebuilt
scripts/windows/dev-vm.sh deploy                       # copy to C:\AlreadyOn and start
scripts/windows/dev-vm.sh logs
```

`deploy` runs the server as a scheduled task, without the service or installer, so you can iterate quickly. Open the printed `https://VM_IP:19900` address in a host browser. To test the installer, copy it with `scp` and run it with `/S`. Use only synthetic media in the VM.
