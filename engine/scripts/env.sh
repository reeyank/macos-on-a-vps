# Common paths. Source this. Override MACL_WORK to move the working tree.
ENGINE_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
MACL_WORK=${MACL_WORK:-$HOME/macos27/eng}
QEMU_SRC=$MACL_WORK/qemu
QEMU_BUILD=$QEMU_SRC/build
QEMU_UPSTREAM=https://github.com/steelbrain/qemu-reims-vgpu
QEMU_BASE=6770eb3195623444f7624ec2c86f2d998f54af14
PATCHES=$ENGINE_DIR/patches/qemu
