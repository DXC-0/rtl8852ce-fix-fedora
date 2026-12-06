# RTL8852CE - AIO Wi-Fi Fix for Fedora

Workaround for the Realtek RTL8852CE (10ec:c852) disappearing after suspend, reboot or shutdown. Written for systems where the adapter only comes back after disconnecting AC power.

Uses the native rtw89 driver on Fedora (non-Atomic).

## Install

Remove any older copy of the fix and reboot before installing.

```bash
sudo bash rtl8852ce-fix-fedora.sh --install
```

Shut down, disconnect AC power, then start the PC again.

## What it does

- Disables CLKREQ, ASPM L1/L1SS and the driver's low-power mode.
- Disables D3cold, runtime PM and supported PCIe link power-saving states.
- Applies power management settings to the upstream PCIe port only if it is dedicated to the Wi-Fi adapter.
- Disables Wi-Fi power saving via iw.
- Reapplies runtime settings at startup, before and after suspend, and every 60 seconds.

The adapter is identified by its PCI ID. No hardcoded PCI addresses, firmware replacements, forced driver reloads or PCIe resets. The initramfs, bootloader and system sleep mode are left untouched.

## Uninstall

```bash
sudo bash rtl8852ce-fix-fedora.sh --uninstall
```

Reboot afterwards to clear the runtime settings and module options.

## Implementation and testing

The installer uses strict Bash settings, dependency checks and locking. It checks for file conflicts, handles SELinux contexts and refuses to overwrite unrelated files or remove modified copies of its own files.

Checks performed: Bash syntax, systemd unit validation, simulated install/uninstall, repeated runs, file conflicts and recovery from an incomplete installation.

Driver options may not apply if the modules are already loaded. Power consumption may increase. This workaround does not fix hardware or firmware defects.
