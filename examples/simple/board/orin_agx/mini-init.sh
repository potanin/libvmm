#!/bin/sh
# /init for the Alpine libvmm guest on AGX Orin.
# Mounts /dev, /proc, /sys, /tmp, /run, then spawns a root shell on
# /dev/ttyTCU0 — the Tegra Combined UART routed via HSP mailboxes
# through the SPE to /dev/ttyACM0 on the host. (Skipping Alpine's
# /sbin/openrc on first boot — heavy, not needed for a shell demo.)
/bin/mount -t devtmpfs devtmpfs /dev
exec 1>/dev/kmsg 2>/dev/kmsg </dev/null
/bin/mount -t proc proc /proc
/bin/mount -t sysfs sys /sys
/bin/mount -t tmpfs tmpfs /tmp
/bin/mount -t tmpfs tmpfs /run
/bin/mkdir -p /var/log /dev/pts
# devpts is required by sshd to allocate PTYs for interactive sessions.
/bin/mount -t devpts -o gid=5,mode=620 devpts /dev/pts

echo "============================================================"
echo "Alpine on AGX Orin via libvmm + seL4"
/bin/uname -a
/bin/cat /etc/alpine-release 2>/dev/null
echo ">>> shell on /dev/ttyTCU0 — type cmd + Enter in tcu-term.py (Ctrl-A to exit) <<<"
/bin/echo ">>> Alpine shell on /dev/ttyTCU0 — welcome <<<" > /dev/ttyTCU0

# stty raw -echo on the TCU so the shell sees bytes directly without
# the kernel tty layer doubling line endings.
/bin/busybox stty -F /dev/ttyTCU0 115200 raw -echo 2>/dev/null

# Spawn a root /bin/sh on ttyTCU0. setsid detaches from PID 1's session
# so the shell owns ttyTCU0 as its controlling tty.
/bin/busybox setsid /bin/sh -c 'exec /bin/sh -i </dev/ttyTCU0 >/dev/ttyTCU0 2>&1' &

# Network + SSH bringup in the background so the TCU shell is usable
# while we wait for it. openssh-server, host keys, root password, and
# /root/.ssh/authorized_keys are all baked into the initrd by
# build-initrd.sh — nothing to install at runtime.
(
    # Wait briefly for tegra-mgbe to settle before yanking eth0 up.
    /bin/sleep 1
    /sbin/ip link set dev eth0 up 2>/dev/null
    /sbin/udhcpc -i eth0 -t 5 -T 3 -A 5 -b -q 2>&1 | /usr/bin/logger -t udhcpc
    /usr/sbin/sshd
    /bin/echo ">>> sshd up: ssh root@$(/sbin/ip -4 -o addr show eth0 | /bin/grep inet | /usr/bin/awk '{print $4}' | /usr/bin/cut -d/ -f1) (key or pw: libvmm)" > /dev/ttyTCU0
) &

# Keep PID 1 alive. Sleep forever rather than spinning an echo loop
# so the shell output isn't interleaved with kmsg messages.
while true; do /bin/sleep 3600; done
