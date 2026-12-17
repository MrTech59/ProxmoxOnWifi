# drivers — Broadcom wireless driver packaging

Component directory for the out-of-tree Broadcom `wl` (broadcom-sta) driver used by the Mac mini Late 2014 BCM4360 (`14e4:43a0`).

```text
drivers/broadcom-wl/
├── build-wl.sh          # fetch matching PVE headers, patch and build wl.ko
├── package-deb.sh       # package wl.ko + blacklist/autoload rules as a .deb
└── patches/             # kernel 6.17+ porting patches (Makefile, timer, cfg80211)
```

Detailed target facts, verified build evidence, injection locations and open risks are in `docs/wl-driver.md`.

Build outputs (`wl.ko`, `*.deb`) are generated locally and ignored by Git. The Broadcom `wl` driver is proprietary; redistribution of compiled binaries requires legal review before publishing an ISO (see `docs/risk-register.md`).
