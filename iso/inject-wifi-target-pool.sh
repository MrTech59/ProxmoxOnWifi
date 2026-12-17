#!/usr/bin/env bash
# Add the seven pinned Wi-Fi .deb packages to an extracted Proxmox VE ISO
# tree's target package pool (/proxmox/packages) and keep its Packages index
# consistent.
#
# extract_data() in Proxmox::Install installs every /proxmox/packages/*.deb
# with dpkg --force-depends/--no-triggers and does not parse Packages, but the
# index is kept consistent for tooling and audits. dists/trixie is not
# configured in the installed target's apt sources and is intentionally left
# unchanged (the installer does not use it).
#
# Re-running with the same payload is idempotent. Existing package files with
# different content or index stanzas for the same package/version with a
# different SHA256 fail closed.
#
# Usage:
#   bash iso/inject-wifi-target-pool.sh <extracted-iso-tree> <payload-dir>
#                                       [--manifest FILE]

set -Eeuo pipefail

export PWE_PROG=inject-wifi-target-pool.sh
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/wifi-payload-common.sh
source "$SCRIPT_DIR/lib/wifi-payload-common.sh"

usage() {
    sed -n '2,/^$/p' "$0"
}

MANIFEST=${MANIFEST:-$PWE_DEFAULT_MANIFEST}
ISO_TREE=''
PAYLOAD=''
while (($#)); do
    case "$1" in
        --manifest) MANIFEST=$2; shift 2 ;;
        --help|-h) usage; exit 0 ;;
        -*) pwe_die "unknown option '$1' (use --help)" ;;
        *)
            if [ -z "$ISO_TREE" ]; then
                ISO_TREE=$1
            elif [ -z "$PAYLOAD" ]; then
                PAYLOAD=$1
            else
                pwe_die "unexpected argument '$1'"
            fi
            shift
            ;;
    esac
done
[ -n "$ISO_TREE" ] && [ -n "$PAYLOAD" ] || pwe_die "usage: $0 <extracted-iso-tree> <payload-dir> [--manifest FILE]"

export MANIFEST
manifest_init
pwe_need perl sha256sum dpkg-deb
[ -d "$ISO_TREE" ] || pwe_die "ISO tree not found: $ISO_TREE"
[ -d "$PAYLOAD" ] || pwe_die "payload dir not found: $PAYLOAD"
ISO_TREE=$(realpath -m "$ISO_TREE")
PAYLOAD=$(realpath -m "$PAYLOAD")

[ -f "$PAYLOAD/.pwe-wifi-payload" ] || pwe_die "not a built Wi-Fi payload directory: $PAYLOAD"
[ "$(cat "$PAYLOAD/.pwe-wifi-payload")" = "$(sha256_file "$MANIFEST")" ] \
    || pwe_die "payload was built from a different manifest than $MANIFEST; rebuild the payload"

PKGDIR="$ISO_TREE/proxmox/packages"
PACKAGES="$PKGDIR/Packages"
[ -d "$PKGDIR" ] || pwe_die "ISO tree lacks proxmox/packages: $PKGDIR"
[ -f "$PACKAGES" ] || pwe_die "ISO tree lacks proxmox/packages/Packages: $PACKAGES"
[ -w "$PKGDIR" ] || pwe_die "package directory is not writable (chmod -R u+w after ISO extraction): $PKGDIR"
[ -w "$PACKAGES" ] || pwe_die "Packages index is not writable: $PACKAGES"
[ -f "$PAYLOAD/packages.tsv" ] || pwe_die "payload missing packages.tsv"
[ -f "$PAYLOAD/Packages.stanzas" ] || pwe_die "payload missing Packages.stanzas"

# --- 1. Copy and verify .deb files -------------------------------------------
copied=0
present=0
while IFS=$'\t' read -r pkg ver arch fn sha size; do
    [ -n "$pkg" ] || continue
    src="$PAYLOAD/debs/$fn"
    dest="$PKGDIR/$fn"
    verify_file_pinned "$src" "$sha" "$size" "$pkg $ver payload .deb"
    ctl_pkg=$(dpkg-deb -f "$src" Package)
    ctl_ver=$(dpkg-deb -f "$src" Version)
    ctl_arch=$(dpkg-deb -f "$src" Architecture)
    [ "$ctl_pkg" = "$pkg" ] && [ "$ctl_ver" = "$ver" ] && [ "$ctl_arch" = "$arch" ] \
        || pwe_die "payload .deb control mismatch for $fn: $ctl_pkg $ctl_ver $ctl_arch"
    if [ -e "$dest" ]; then
        verify_file_pinned "$dest" "$sha" "$size" "existing target pool package $fn"
        present=$((present + 1))
    else
        install -m 644 "$src" "$dest"
        verify_file_pinned "$dest" "$sha" "$size" "installed target pool package $fn"
        copied=$((copied + 1))
    fi
done <"$PAYLOAD/packages.tsv"
pwe_log "target pool .deb files: $present already present, $copied copied"

# --- 2. Update Packages index atomically -------------------------------------
PACKAGES="$PACKAGES" STANZAS="$PAYLOAD/Packages.stanzas" perl - <<'PERLEOF'
use strict;
use warnings;
use File::Basename qw(dirname);
use File::Temp qw(tempfile);

my $packages = $ENV{PACKAGES} or die "PACKAGES not set\n";
my $stanzas_path = $ENV{STANZAS} or die "STANZAS not set\n";

sub read_stanzas {
    my ($path) = @_;
    open my $fh, '<', $path or die "cannot read $path: $!\n";
    my @stanzas;
    my @lines;
    while (my $line = <$fh>) {
        if ($line =~ /^\s*$/) {
            if (@lines) {
                push @stanzas, join('', @lines);
                @lines = ();
            }
        } else {
            push @lines, $line;
        }
    }
    push @stanzas, join('', @lines) if @lines;
    close $fh;
    return @stanzas;
}

sub field {
    my ($stanza, $name) = @_;
    if ($stanza =~ /^\Q$name\E:[ \t]*(.*?)\s*$/m) {
        return $1;
    }
    return;
}

my @existing = read_stanzas($packages);
my @desired = read_stanzas($stanzas_path);
die "payload Packages.stanzas is empty\n" if !@desired;

my %desired_by_pkg;
my @desired_order;
for my $stanza (@desired) {
    my $pkg = field($stanza, 'Package');
    die "payload stanza missing Package field\n" if !defined $pkg;
    die "duplicate payload stanza for $pkg\n" if exists $desired_by_pkg{$pkg};
    $desired_by_pkg{$pkg} = $stanza;
    push @desired_order, $pkg;
}

my %seen;
my @out;
my ($unchanged, $replaced) = (0, 0);
for my $stanza (@existing) {
    my $pkg = field($stanza, 'Package');
    if (!defined $pkg || !exists $desired_by_pkg{$pkg}) {
        push @out, $stanza;
        next;
    }
    if ($stanza eq $desired_by_pkg{$pkg}) {
        push @out, $stanza;
        $seen{$pkg} = 1;
        $unchanged++;
        next;
    }
    my $old_ver = field($stanza, 'Version') // '';
    my $old_sha = field($stanza, 'SHA256') // '';
    my $new_ver = field($desired_by_pkg{$pkg}, 'Version') // '';
    my $new_sha = field($desired_by_pkg{$pkg}, 'SHA256') // '';
    if ($old_ver eq $new_ver && $old_sha eq $new_sha) {
        # Same package version/bytes with different index formatting: normalize.
        push @out, $desired_by_pkg{$pkg};
        $seen{$pkg} = 1;
        $replaced++;
        next;
    }
    die "Packages index conflict for $pkg: existing version=$old_ver sha256=$old_sha, payload version=$new_ver sha256=$new_sha\n";
}

my $added = 0;
for my $pkg (@desired_order) {
    next if $seen{$pkg};
    push @out, $desired_by_pkg{$pkg};
    $added++;
}

my ($fh, $tmp) = tempfile('Packages.pwe.XXXXXX', DIR => dirname($packages));
binmode $fh;
for my $stanza (@out) {
    $stanza =~ s/\s+\z//;
    print {$fh} $stanza, "\n\n" or die "write failed: $!\n";
}
close $fh or die "close failed: $!\n";
chmod 0644, $tmp or die "chmod failed: $!\n";
rename $tmp, $packages or die "rename $tmp -> $packages failed: $!\n";
print "Packages index: existing=$unchanged replaced=$replaced added=$added total=" . scalar(@out) . "\n";
PERLEOF

# --- 3. Verify index consistency ---------------------------------------------
while IFS=$'\t' read -r pkg ver arch fn sha size; do
    [ -n "$pkg" ] || continue
    grep -q "^Package: ${pkg}\$" "$PACKAGES" || pwe_die "Packages index lacks $pkg after update"
    grep -q "^Filename: \./${fn}\$" "$PACKAGES" || pwe_die "Packages index lacks Filename for $fn"
    grep -q "^SHA256: ${sha}\$" "$PACKAGES" || pwe_die "Packages index lacks SHA256 for $fn"
    [ "$(grep -c "^Package: ${pkg}\$" "$PACKAGES")" = "1" ] \
        || pwe_die "Packages index has duplicate stanzas for $pkg"
done <"$PAYLOAD/packages.tsv"

echo "Target package pool updated in $ISO_TREE"
echo "  packages: $(wc -l <"$PAYLOAD/packages.tsv") added/verified"
echo "  index: $PACKAGES"
echo "  note: dists/trixie is intentionally unchanged (not used by the installer)"
