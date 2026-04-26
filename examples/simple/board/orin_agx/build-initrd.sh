#!/bin/bash
# Rebuild the libvmm simple-example initrd from Alpine's aarch64 minirootfs.
#
# Phase 1.1: replace the original 4 MB busybox-only rootfs with an Alpine
# 3.19 minirootfs (~10 MB extracted) so the guest gets bash, less, vi, real
# musl libc, and a proper /etc/passwd setup. Our /init (mini-init.sh) skips
# /sbin/openrc and spawns a root shell directly on /dev/ttyTCU0.
#
# We use Linux's usr/gen_init_cpio so the manifest can declare /dev/console
# as a char node (5:1) without root — same reason as before. The output
# cpio.gz lands at the libvmm Makefile's expected hash-named path so
# `make` picks it up unchanged.
set -eu
cd "$(dirname "$0")"

BOARD_DIR="$(pwd)"
BUILD_DIR="$(cd ../../build && pwd)"
LINUX_DIR="$(cd ../../../../../linux-build/linux 2>/dev/null && pwd || true)"
GEN_INIT_CPIO="$LINUX_DIR/usr/gen_init_cpio"

ALPINE_TAR="$(cd ../../../../../alpine-rootfs 2>/dev/null && pwd)/alpine-minirootfs-3.19.1-aarch64.tar.gz"
PREBUILT="$BUILD_DIR/6dcd1debf64e6d69b178cd0f46b8c4ae7cebe2a5-rootfs.cpio.gz"
EXTRACT_DIR="$(mktemp -d -t libvmm-initrd-XXXXXX)"
# `sudo rm -rf` so cleanup works after chroot creates root-owned files.
# Falls back to plain rm if sudo isn't available (early-error path before
# any sudo invocation).
trap 'sudo -n rm -rf "$EXTRACT_DIR" 2>/dev/null || rm -rf "$EXTRACT_DIR" 2>/dev/null' EXIT

if [ ! -x "$GEN_INIT_CPIO" ]; then
    echo "error: need Linux's usr/gen_init_cpio — run make -C $LINUX_DIR usr/gen_init_cpio" >&2
    exit 1
fi
if [ ! -f "$ALPINE_TAR" ]; then
    echo "error: expected Alpine tarball at $ALPINE_TAR" >&2
    echo "       fetch with: curl -O https://dl-cdn.alpinelinux.org/alpine/v3.19/releases/aarch64/alpine-minirootfs-3.19.1-aarch64.tar.gz" >&2
    exit 1
fi

# Extract Alpine. tar handles the special files; we'll skip ./dev in the
# manifest below and recreate /dev/console as a char node via gen_init_cpio.
cd "$EXTRACT_DIR"
tar -xzf "$ALPINE_TAR" --no-same-owner

# Override /init with our custom one (Alpine's /sbin/init is busybox + openrc;
# we skip openrc on first boot since it'd fail without setting up a lot of
# services we don't have).
cp "$BOARD_DIR/mini-init.sh" init
chmod +x init

# Bake openssh-server + host keys + authorized_keys into the rootfs so the
# guest comes up with sshd ready immediately, no per-boot apk install needed
# (and offline-capable).
#
# We run apk against the Alpine rootfs via `sudo chroot` — Ubuntu's
# AppArmor `apparmor_restrict_unprivileged_userns=1` blocks `unshare -r`
# and `bwrap`, so the unprivileged user-namespace path doesn't work here.
# binfmt_misc has qemu-aarch64 registered with the F flag, so chrooted
# aarch64 binaries execute transparently without copying qemu-static in.
HOST_PUBKEY="${HOST_PUBKEY:-$HOME/.ssh/id_rsa.pub}"
if [ ! -f "$HOST_PUBKEY" ]; then
    echo "error: no SSH pubkey at $HOST_PUBKEY (set HOST_PUBKEY=... to override)" >&2
    exit 1
fi

# minirootfs has no CA bundle; switch apk repos to http.
sed -i 's|https://|http://|' "$EXTRACT_DIR/etc/apk/repositories"
# Need DNS inside the chroot to fetch packages.
cp /etc/resolv.conf "$EXTRACT_DIR/etc/resolv.conf"

echo "[build-initrd] baking openssh-server (sudo prompt may appear)..."
# Minimal /dev nodes the chroot needs: apk uses /dev/null, ssh-keygen
# wants /dev/urandom, etc. The manifest walker below skips ./dev entirely,
# so these don't end up in the final cpio.
sudo mknod -m 666 "$EXTRACT_DIR/dev/null"    c 1 3
sudo mknod -m 666 "$EXTRACT_DIR/dev/zero"    c 1 5
sudo mknod -m 644 "$EXTRACT_DIR/dev/random"  c 1 8
sudo mknod -m 644 "$EXTRACT_DIR/dev/urandom" c 1 9

sudo chroot "$EXTRACT_DIR" /sbin/apk --no-cache add openssh-server >/dev/null
sudo chroot "$EXTRACT_DIR" /usr/bin/ssh-keygen -A -q
sudo chroot "$EXTRACT_DIR" /bin/sh -c "echo 'root:libvmm' | chpasswd" 2>/dev/null
sudo sed -i 's|^#\?PermitRootLogin.*|PermitRootLogin yes|' "$EXTRACT_DIR/etc/ssh/sshd_config"

sudo mkdir -p "$EXTRACT_DIR/root/.ssh"
sudo chmod 700 "$EXTRACT_DIR/root/.ssh"
sudo cp "$HOST_PUBKEY" "$EXTRACT_DIR/root/.ssh/authorized_keys"
sudo chmod 600 "$EXTRACT_DIR/root/.ssh/authorized_keys"
# Hand the rootfs back to this user so gen_init_cpio can read it without sudo.
sudo chown -R "$(id -u):$(id -g)" "$EXTRACT_DIR"

# Strip the resolv.conf we copied for build-time fetches.
rm -f "$EXTRACT_DIR/etc/resolv.conf"

# Build the cpio manifest. Walk the extracted tree and emit appropriate
# entries for files / dirs / symlinks. Skip ./dev entirely (handled below).
MANIFEST=$(mktemp)
{
    # Mandatory infrastructure not in the Alpine tarball
    echo "dir /dev 755 0 0"
    echo "nod /dev/console 622 0 0 c 5 1"
    echo "file /init $EXTRACT_DIR/init 755 0 0"

    # Walk Alpine's tree.
    cd "$EXTRACT_DIR"
    find . -mindepth 1 \
           \( -path ./dev -o -path ./init \) -prune -o -print | \
    while read entry; do
        rel="${entry#./}"
        if [ -L "$entry" ]; then
            tgt=$(readlink "$entry")
            echo "slink /$rel $tgt 777 0 0"
        elif [ -d "$entry" ]; then
            mode=$(stat -c '%a' "$entry")
            echo "dir /$rel $mode 0 0"
        elif [ -f "$entry" ]; then
            mode=$(stat -c '%a' "$entry")
            # Preserve setuid/setgid bits if present (busybox in Alpine has
            # 4755, su/passwd/etc. similar).
            echo "file /$rel $entry $mode 0 0"
        fi
    done
} > "$MANIFEST"

"$GEN_INIT_CPIO" "$MANIFEST" | gzip -9 > "$PREBUILT.new"
mv "$PREBUILT.new" "$PREBUILT"
rm -f "$MANIFEST"

echo "wrote $PREBUILT ($(stat -c '%s' $PREBUILT) bytes)"
