#!/bin/sh

# Check the published feed and install.sh with the router's own tools, in
# official OpenWrt rootfs containers (x86-64), one per release. Needs Docker
# and network access; run it away from the coordinator:
#
#   bin/run-heavy --on ci --back build/stand . -- scripts/test-stand.sh
#   FEED_STAND_RELEASES=25.12.6 scripts/test-stand.sh
#
# For each release it proves:
#   1. every package in the feed, not only packages.adb, carries a signature
#      that verifies against the publisher key alone, and the router's apk
#      rejects an unsigned package (so the check can fail);
#   2. install.sh sets the feed up, apk update reports nothing UNTRUSTED, and
#      the member packages install for the router architecture into a
#      separate root without --allow-untrusted;
#   3. the key and the feed entry are in sysupgrade's keep list, travel in the
#      settings backup, and a fresh system restored from that backup refreshes
#      the feed with them.
#
# The container's own target differs from the feed's, so /etc/openwrt_release
# is rewritten inside it for install.sh. No real router is involved.

set -eu

root="$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)"
. "$root/feed.env"

releases="${FEED_STAND_RELEASES:-25.12.5 $FEED_OPENWRT_VERSION}"
out="$root/build/stand"
packages="${FEED_STAND_PACKAGES:-luci-app-wrqr luci-app-overview-manager swanmon strongswan-default}"

command -v docker >/dev/null 2>&1 || { printf 'Docker is required\n' >&2; exit 1; }
case "$(uname -m)" in
	x86_64 | amd64) ;;
	*) printf 'run this on an x86_64 Docker host\n' >&2; exit 1 ;;
esac

mkdir -p "$out"
rm -f "$out"/*

# shellcheck disable=SC2016
stage_router='
set -eu
fail() { printf "stand %s: %s\n" "$REL" "$*" >&2; exit 1; }
untrusted() { ! grep -qi untrusted "$1" || { cat "$1" >&2; fail "$2"; }; }

sed -i -e "s|^DISTRIB_TARGET=.*|DISTRIB_TARGET='"'"'$TARGET'"'"'|" \
	-e "s|^DISTRIB_ARCH=.*|DISTRIB_ARCH='"'"'$ARCH'"'"'|" /etc/openwrt_release

# 2. install.sh as a router runs it.
sh /feed/install.sh >/tmp/install.log 2>&1 || { cat /tmp/install.log >&2; fail "install.sh failed"; }
untrusted /tmp/install.log "install.sh: UNTRUSTED"
apk update >/tmp/update.log 2>&1 || { cat /tmp/update.log >&2; fail "apk update failed"; }
untrusted /tmp/update.log "apk update: UNTRUSTED"
grep -F "$FEED_BASE" /tmp/update.log >/dev/null || fail "apk update did not read the feed"
echo "ok   install.sh and apk update, no UNTRUSTED"

# 1. Every package against the publisher key alone.
mkdir -p /tmp/pub /tmp/pkg
cp /etc/apk/keys/nikitid-openwrt-release.pem /tmp/pub/
wget -q -O /tmp/SHA256SUMS "$FEED_BASE/SHA256SUMS" || fail "no SHA256SUMS"
count=0
for name in $(awk "/\\.apk\$/ { print \$2 }" /tmp/SHA256SUMS); do
	wget -q -O "/tmp/pkg/$name" "$FEED_BASE/$name" || fail "download failed: $name"
	apk --keys-dir /tmp/pub verify "/tmp/pkg/$name" >/dev/null 2>&1 ||
		fail "package is not signed by the publisher key: $name"
	count=$((count + 1))
done
[ "$count" -gt 0 ] || fail "the feed lists no package"
(cd /tmp/pkg && grep "\\.apk\$" /tmp/SHA256SUMS | sha256sum -c -s) || fail "checksum mismatch"
apk --keys-dir /tmp/pub verify /tmp/pkg/*.apk >/dev/null 2>&1 || fail "verify of the set failed"
echo "ok   $count packages verify against the publisher key alone"

# Controls, so a pass means something: the same package against another key,
# and a package without any signature (made by Alpine apk-tools 3 outside).
mkdir -p /tmp/other
cp /etc/apk/keys/openwrt-25.12.pem /tmp/other/
first="$(ls /tmp/pkg/*.apk | head -1)"
if apk --keys-dir /tmp/other verify "$first" >/tmp/neg.log 2>&1; then
	fail "a package verified against an unrelated key"
fi
grep -q UNTRUSTED /tmp/neg.log || fail "unexpected verify error: $(cat /tmp/neg.log)"
if apk --keys-dir /tmp/pub verify /out/unsigned.apk >/tmp/neg.log 2>&1; then
	fail "an unsigned package verified: the check proves nothing"
fi
echo "ok   rejected: foreign key (UNTRUSTED) and unsigned package ($(tr "\n" " " </tmp/neg.log | cut -c1-50))"

# 2b. Install for the router architecture, signatures enforced, no scripts.
repos=""
for url in $(sed -e "s|targets/[^/]*/[^/]*/|targets/$TARGET/|" -e "s|/packages/[^/]*/\\([a-z]*\\)/packages.adb|/packages/$ARCH/\\1/packages.adb|" \
	/etc/apk/repositories.d/distfeeds.list | grep -v "^#"); do
	case "$url" in
		*/kmods/*) continue ;;
		*/targets/*/packages/packages.adb) target_url="$url" ;;
	esac
	repos="$repos -X $url"
done
# Kernel modules live under a directory named after the target kernel, which
# differs from that of the container: take it from the listing of the target.
kmods="${target_url%/packages/packages.adb}/kmods/"
kdir="$(wget -q -O - "$kmods" | grep -o "href=.[0-9][^/]*/" | head -1 | cut -c7-)"
[ -n "$kdir" ] || fail "no kmods directory at $kmods"
repos="$repos -X ${kmods}${kdir}packages.adb"
# One retry: a dropped download from downloads.openwrt.org is not a finding.
for attempt in 1 2; do
	rm -rf /tmp/target
	# shellcheck disable=SC2086
	apk --root /tmp/target --initdb --arch "$ARCH" --keys-dir /etc/apk/keys \
		--repositories-file /dev/null $repos -X "$FEED_BASE/packages.adb" \
		--no-scripts --no-cache --no-interactive add $PACKAGES >/tmp/add.log 2>&1 && break
	grep -q "wget: exited with error" /tmp/add.log && [ "$attempt" = 1 ] && continue
	tail -30 /tmp/add.log >&2; fail "install for $ARCH failed"
done
untrusted /tmp/add.log "apk add: UNTRUSTED"
for p in $PACKAGES; do
	apk --root /tmp/target info --installed "$p" >/dev/null 2>&1 || fail "$p is not installed"
done
echo "ok   installed for $ARCH without --allow-untrusted: $PACKAGES"

# 3. sysupgrade keep list and settings backup.
sysupgrade -l >/tmp/keep.list
for f in /etc/apk/keys/nikitid-openwrt-release.pem /etc/apk/repositories.d/nikitid-openwrt.list; do
	grep -qxF "$f" /tmp/keep.list || fail "sysupgrade does not keep $f"
done
sysupgrade -b /out/backup-$REL.tar.gz >/dev/null 2>&1 || fail "sysupgrade -b failed"
tar -tzf /out/backup-$REL.tar.gz >/tmp/backup.list
for f in etc/apk/keys/nikitid-openwrt-release.pem etc/apk/repositories.d/nikitid-openwrt.list etc/sysupgrade.conf; do
	grep -qxF "$f" /tmp/backup.list || fail "the backup lacks /$f"
done
echo "ok   key and feed entry are kept by sysupgrade and are in the backup"
'

# shellcheck disable=SC2016
stage_restored='
set -eu
fail() { printf "stand %s: %s\n" "$REL" "$*" >&2; exit 1; }
[ ! -e /etc/apk/keys/nikitid-openwrt-release.pem ] || fail "fresh image already has the key"
# What sysupgrade does with the saved settings on the first boot of the new image.
# Docker bind-mounts hosts and resolv.conf, which tar cannot replace.
mkdir /tmp/restore
tar -C /tmp/restore -xzf /out/backup-$REL.tar.gz
rm -f /tmp/restore/etc/hosts /tmp/restore/etc/resolv.conf /tmp/restore/etc/hostname
cp -a /tmp/restore/. /
[ "$(sha256sum /etc/apk/keys/nikitid-openwrt-release.pem | cut -d" " -f1)" = "$TRUST" ] ||
	fail "restored key does not match the pinned checksum"
apk update >/tmp/update.log 2>&1 || { cat /tmp/update.log >&2; fail "apk update failed after restore"; }
! grep -qi untrusted /tmp/update.log || { cat /tmp/update.log >&2; fail "UNTRUSTED after restore"; }
grep -F "$FEED_BASE" /tmp/update.log >/dev/null || fail "the restored system does not read the feed"
grep -qxF /etc/apk/keys/nikitid-openwrt-release.pem /etc/sysupgrade.conf ||
	fail "the next upgrade would drop the key"
echo "ok   restored settings on a fresh image: feed refreshes, next upgrade keeps it too"
'

# An unsigned package for the control; the router image has no mkpkg.
docker run --rm -v "$out:/out" alpine:edge sh -c \
	'apk mkpkg --info name:stand-unsigned --info version:1-r1 --info arch:noarch \
		--info "description:unsigned control" --output /out/unsigned.apk' >/dev/null

status=0
for rel in $releases; do
	image="openwrt/rootfs:x86-64-$rel"
	docker pull -q "$image" >/dev/null
	log="$out/$rel.log"
	printf '== OpenWrt %s\n' "$rel" | tee "$log"
	if docker run --rm -v "$root:/feed:ro" -v "$out:/out" \
		-e REL="$rel" -e TARGET="$FEED_OPENWRT_TARGET" -e ARCH="$FEED_OPENWRT_ARCH" \
		-e FEED_BASE="$FEED_BASE" -e PACKAGES="$packages" \
		"$image" sh -c "$stage_router" >>"$log" 2>&1 &&
		docker run --rm -v "$out:/out:ro" \
			-e REL="$rel" -e TRUST="$FEED_TRUST_SHA256" -e FEED_BASE="$FEED_BASE" \
			"$image" sh -c "$stage_restored" >>"$log" 2>&1; then
		sed 1d "$log"
		printf 'PASS %s\n' "$rel"
	else
		sed 1d "$log"
		printf 'FAIL %s\n' "$rel"
		status=1
	fi
done
exit "$status"
