# Skip Setup Assistant offline (no macOS host, no kernel modules on the host)

Under TCG on 4 shared cores, Setup Assistant sat on its Language page for 30+ min, so we
write the Data volume directly instead:

1. Build a throwaway x86-64 Linux 6.12 kernel (x86_64_defconfig + kvm_guest.config + MODULES)
   and linux-apfs-rw (github.com/linux-apfs/linux-apfs-rw, experimental `readwrite`).
2. Boot it under `qemu-system-x86_64 -accel tcg` with a busybox initramfs (`init` here) and the
   VM's raw `disk.img` as virtio. `apfsmode=probe` lists volumes (Data is /dev/vda2 vol=5 on a
   reims-restore disk; unencrypted) and dumps the plists we merge; `apfsmode=write` copies the payload.
3. `mkpayload.py OUT USER PASS` makes the payload: a local user record with a
   SALTED-SHA512-PBKDF2 ShadowHashData (uid 501, gid 20), `/var/db/.AppleSetupDone`,
   `com.openssh.sshd` = false in launchd's disabled.plist (Remote Login on), autoLoginUser +
   `/etc/kcpassword`, and `~/.skipbuddy`.

Take a reflink copy of disk.img first (`cp --reflink=always`); the APFS write support is experimental.
