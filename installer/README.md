# installer — Proxmox installer Wi-Fi integration

The installer integration lives in `installer/wifi/`:

```text
installer/wifi/
├── bin/pwe-wifi-stage.sh       # CLI entry point: detect, scan, connect, status, disconnect, export-config, run
├── lib/                        # backend, common helpers, persistence export, interactive console UI
├── templates/                  # wifi.htm page and interfaces drop-in template
├── proxmox/
│   ├── Proxmox/Install/WiFi.pm # Perl/GTK frontend module for the graphical installer
│   ├── patches/                # conditional wifi step patch for proxinstall and the html Makefile
│   └── INTEGRATION.txt         # installer-squashfs layout, patch details, runtime state and T6 boundary
└── tests/
    ├── test-pwe-wifi-stage.sh  # mocked backend/export/interactive flow tests
    ├── test-wifi-ui.pl         # WiFi.pm + real backend GUI integration tests (stubbed GTK)
    └── lib/                    # Gtk3/Glib/Proxmox test stubs
```

Live injection is handled by `iso/inject-wifi-installer.sh`, which
`iso/inject-wifi-live.sh` calls after the T4 payload. The patched installer
adds the Wi-Fi page only when `/sys/class/net` exposes a wireless interface;
Ethernet-only installs keep the stock workflow. Live-invoked stage scripts avoid
bash process substitution (the live initrd has no `/dev/fd`), and DHCP uses a
generated `dhclient-IFACE.conf` timeout accepted by ISC `dhclient` 4.4.3-P1.
On success the stage fills the existing `Config` network fields and updates the
in-memory `RunEnv` view so the stock `ipconf` page shows the wireless interface
and live address, gateway and DNS. T6 persists the selected connection into the target
(`host-net/`, invoked from the T4 `Install.pm` target hook only when
`/run/proxmox-wifi/result.env` exists; see `docs/wifi-host-networking.md`).

See `docs/wifi-installer.md` for the user flow, recovery behavior, security
handling of the WPA2 passphrase, exact injection/verification commands and
evidence. See `installer/wifi/proxmox/INTEGRATION.txt` for installed paths and
patch details. The compiled TUI and auto-installer frontends are not modified
by T5; they retain standard wired/auto behavior.
