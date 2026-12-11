#!/bin/sh
# Clona el rootfs de la SD al SSD USB con PARTUUIDs nuevos (MBR: 512M FAT +
# resto ext4). Para k3s: parar el servicio antes, para copiar un estado
# consistente.
#
# Uso: clone-ssd.sh   (como root en el nodo; destino /dev/sda)
#
# Despues del clon:
#  - arranque 100 % USB: BOOT_ORDER=0xf14 y reiniciar.
#  - hibrido: cambiar en el SSD /etc/fstab /boot/firmware al PARTUUID de la SD,
#    apuntar el cmdline.txt de la SD a root=PARTUUID=<ssd-root> y poner
#    BOOT_ORDER=0xf41. Ver docs/ssd-ha.md.

SRC_DISK=/dev/mmcblk0
DST_DISK=/dev/sda

log() { echo "[clone-ssd] $*"; }
die() { echo "[clone-ssd] ERROR: $*" >&2; exit 1; }

# --- Guardas de seguridad ---
[ -b "$DST_DISK" ] || die "$DST_DISK no existe"
[ -b "${SRC_DISK}p2" ] || die "no encuentro la SD"
ROOT_SRC=$(findmnt -no SOURCE /)
case "$ROOT_SRC" in
  *mmcblk0*) : ;;
  *) die "el root actual no está en la SD ($ROOT_SRC)" ;;
esac
if mount | grep -q "^${DST_DISK}"; then die "$DST_DISK está montado"; fi
DST_SIZE=$(blockdev --getsize64 "$DST_DISK")
[ "$DST_SIZE" -gt 100000000000 ] || die "tamaño inesperado en $DST_DISK"
[ "$DST_SIZE" -lt 130000000000 ] || die "tamaño inesperado en $DST_DISK"

# --- Parar k3s para copiar un estado consistente ---
log "parando k3s"
systemctl stop k3s || true

# --- Particionar y formatear ---
log "particionando $DST_DISK"
wipefs -a "$DST_DISK" >/dev/null
sfdisk --quiet "$DST_DISK" <<EOF
label: dos
,512M,c
,,83
EOF
partprobe "$DST_DISK" || true
sleep 2

log "formateando"
mkfs.vfat -F 32 -n bootfs "${DST_DISK}1" >/dev/null
mkfs.ext4 -F -L rootfs "${DST_DISK}2" >/dev/null

mkdir -p /mnt/ssd /mnt/ssdboot
mount "${DST_DISK}2" /mnt/ssd
mount "${DST_DISK}1" /mnt/ssdboot

# --- Copiar rootfs y boot ---
log "copiando rootfs (puede tardar varios minutos)"
rsync -aHAXx --numeric-ids \
  --exclude=/proc --exclude=/sys --exclude=/dev --exclude=/run \
  --exclude=/tmp --exclude=/mnt --exclude=/media --exclude=/boot/firmware \
  / /mnt/ssd/

log "copiando /boot/firmware"
rsync -aHX --numeric-ids /boot/firmware/ /mnt/ssdboot/

# --- Reapuntar fstab y cmdline a los UUIDs nuevos ---
OLD_BOOT=$(blkid -s PARTUUID -o value "${SRC_DISK}p1")
OLD_ROOT=$(blkid -s PARTUUID -o value "${SRC_DISK}p2")
OLD_UUID=$(blkid -s UUID -o value "${SRC_DISK}p2")
NEW_BOOT=$(blkid -s PARTUUID -o value "${DST_DISK}1")
NEW_ROOT=$(blkid -s PARTUUID -o value "${DST_DISK}2")
NEW_UUID=$(blkid -s UUID -o value "${DST_DISK}2")

log "boot: $OLD_BOOT -> $NEW_BOOT"
log "root: $OLD_ROOT -> $NEW_ROOT (uuid $NEW_UUID)"

sed -i "s|PARTUUID=${OLD_BOOT}|PARTUUID=${NEW_BOOT}|g; s|PARTUUID=${OLD_ROOT}|PARTUUID=${NEW_ROOT}|g; s|UUID=${OLD_UUID}|UUID=${NEW_UUID}|g" /mnt/ssd/etc/fstab
sed -i "s|root=PARTUUID=${OLD_ROOT}|root=PARTUUID=${NEW_ROOT}|" /mnt/ssdboot/cmdline.txt

# --- Verificaciones ---
if grep -q "$OLD_ROOT" /mnt/ssdboot/cmdline.txt; then die "cmdline sigue con el PARTUUID viejo"; fi
if grep -q "$OLD_ROOT" /mnt/ssd/etc/fstab; then die "fstab sigue con el PARTUUID viejo"; fi
grep -q "root=PARTUUID=${NEW_ROOT}" /mnt/ssdboot/cmdline.txt || die "cmdline no apunta al SSD"
[ -f /mnt/ssdboot/config.txt ] || die "falta config.txt en el boot del SSD"
[ -x /mnt/ssd/usr/local/bin/k3s ] || die "falta k3s en el root del SSD"

sync
umount /mnt/ssdboot
umount /mnt/ssd

log "OK: boot=$NEW_BOOT root=$NEW_ROOT"
