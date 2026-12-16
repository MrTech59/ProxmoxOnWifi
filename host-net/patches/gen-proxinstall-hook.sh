#!/usr/bin/env bash
set -euo pipefail
mkdir -p /tmp/pwe-patch/a/usr/bin /tmp/pwe-patch/b/usr/bin
cp ~/pve-build/installer-sqfs/usr/bin/proxinstall /tmp/pwe-patch/a/usr/bin/proxinstall
cp /tmp/pwe-patch/a/usr/bin/proxinstall /tmp/pwe-patch/b/usr/bin/proxinstall
python3 - <<'PYEOF'
path = '/tmp/pwe-patch/b/usr/bin/proxinstall'
s = open(path).read()
old = """    eval { Proxmox::Install::extract_data() };
    my $err = $@;

    $gtk_state->{next_btn}->set_sensitive(1);"""
new = """    eval { Proxmox::Install::extract_data() };
    my $err = $@;

    if (!$err && -x '/usr/share/proxmox-wifi/bin/pwe-host-net-apply.sh') {
        my $rc = system('/usr/share/proxmox-wifi/bin/pwe-host-net-apply.sh', '--target-root', '/target');
        if ($rc != 0) {
            Proxmox::Log::warn("proxmox-wifi: host network persistence setup failed (rc=$rc)\\n");
        }
    }

    $gtk_state->{next_btn}->set_sensitive(1);"""
assert s.count(old) == 1, s.count(old)
open(path, 'w').write(s.replace(old, new))
PYEOF
cd /tmp/pwe-patch
diff -u a/usr/bin/proxinstall b/usr/bin/proxinstall > hostnet-hook.patch || true
cat hostnet-hook.patch
