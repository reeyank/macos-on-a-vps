# QEMU flags for every macOS boot (sourced by macos27-vps.sh and snap/vmsnap.sh).
# The TCG speed-up patches (engine/patches/qemu 0002-0007; numbered 0001-0006 below) are env-gated; 0005 is always on.
#   0002 QEMU_PAUTH_FAST  0003 QEMU_FAST_RET  0004 QEMU_WFE_EXCL_NS  0006 QEMU_FAST_IND (398 -> 351 s median to desktop, speed-wall)
# pmu=off: a stock pmu-on boot hung once for 22+ min (speed-wall track). QEMU_EXTRA adds raw QEMU args, e.g.
# QEMU_EXTRA="-accel tcg,tb-size=2048" (the root-cause track's idea; unmeasured, costs 1 GiB more host RAM and save size).
# Engine knobs (MACL engine QEMU, engine/patches/qemu): QEMU_MACL=1 enables the arm64 -> x86-64 tier; QEMU_MACL_STATS=N prints
# coverage and the execution-weighted decline list every N s; QEMU_MACL_DEBUG=1 logs blocks and declines;
# QEMU_MACL_PRECISE_FLAGS=1 turns off lazy NZCV. Empty = unset.
QEMU_FLAGS=(--env REIMS_ALLOW_OLD_KERNEL=1 --env QEMU_WFE_EXCL_NS=50000 --env QEMU_PAUTH_FAST=1
            --env QEMU_FAST_RET=1 --env "QEMU_FAST_IND=${FAST_IND:-1}"
            --env "QEMU_MACL=${QEMU_MACL:-}" --env "QEMU_MACL_STATS=${QEMU_MACL_STATS:-}"
            --env "QEMU_MACL_DEBUG=${QEMU_MACL_DEBUG:-}" --env "QEMU_MACL_PRECISE_FLAGS=${QEMU_MACL_PRECISE_FLAGS:-}"
            --extra-args "-cpu max,pmu=off${QEMU_EXTRA:+ $QEMU_EXTRA}")
# bench2: QEMU_ENV_EXTRA="K=V K2=V2" passes more env to QEMU (e.g. QEMU_HFLAGS_CHECK=1,
# QEMU_MACL_HLE=/abs/table QEMU_MACL_HLE_SLIDE=0, QW_CONFIG=/abs/config.cpio for tools/qemu-wrap.sh)
for _kv in ${QEMU_ENV_EXTRA:-}; do QEMU_FLAGS+=(--env "$_kv"); done; unset _kv
