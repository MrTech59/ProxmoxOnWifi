# installer — Proxmox installer Wi-Fi integration

The installer integration lives in `installer/wifi/`:

```text
installer/wifi/
├── bin/pwe-wifi-stage.sh       # CLI entry point: detect, scan, connect, status, disconnect, export-config, run
├── lib/                        # backend, common helpers, persistence export, interactive UI
├── templates/                  # wifi.htm page and interfaces drop-in template
├── proxmox/
│   ├── Proxmox/Install/WiFi.pm # Perl GTK frontend module
│   ├── patches/                # patches for proxinstall and the html Makefile
│   └── INTEGRATION.txt         # exact installer-squashfs layout and runtime notes
└── tests/test-pwe-wifi-stage.sh
```

See `installer/wifi/proxmox/INTEGRATION.txt` for the live-installer installation layout and runtime state, and `docs/installer-integration-design.md` for the architecture. The CLI/backend behavior is covered by mocked tests (`bash installer/wifi/tests/test-pwe-wifi-stage.sh`); full installer integration is verified through the ISO and QEMU/physical test milestones.
