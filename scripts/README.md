# scripts — target hardware audit utilities

| Script | Purpose |
|---|---|
| `detect-macmini-hardware.sh` | Read-only hardware audit to run on the Mac mini (live environment or installed Linux). Reports OS, PCI/USB devices, network/wireless interfaces, driver modules, rfkill and relevant kernel messages. Does not install packages, load modules, change networking or print Wi-Fi credentials. |

## Usage

```bash
bash scripts/detect-macmini-hardware.sh
bash scripts/detect-macmini-hardware.sh --output hardware-report.txt
bash scripts/detect-macmini-hardware.sh --help
```

Reports can contain MAC/IP addresses and kernel log details; review them before publishing. Build-environment bootstrap and checks live in `build/`, not here.
