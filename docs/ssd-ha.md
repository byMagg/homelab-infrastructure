# Sistema en SSD y alta disponibilidad

Estado (2026-12-12): **cluster0 arranca del SSD** y la **HA con 3 servers
(etcd embebido) está aplicada**. cluster1 y cluster2 siguen en la SD. El backup
SQLite de la Fase 7 queda obsoleto hasta pasarlo a snapshots de etcd.

Nota: el SSD de cluster0 acabó con el **sistema antiguo clonado con
`rpi-clone`** (se probó antes la instalación limpia y también arrancó; el clon
se hizo después a petición). `rpi-clone` deja vacía la partición de boot porque
desmonta `/boot/firmware` del origen: hay que copiarla a mano después.

## Objetivo

1. Que la raíz del sistema viva en el SSD y la SD deje de ser disco de sistema
   (se retiran las mitigaciones de desgaste: journald en RAM y coredumps off).
2. Pasar de 1 server + 2 agentes a **3 servers con etcd embebido** (tolera 1
   nodo caído sin perder quórum).

## Hardware: lo que se ha verificado

Los tres SSD son **Kingston SV300S37A120G** (SandForce, 120 GB, usados). SMART
sano: 0 bloques retirados, 0 reasignados, 0 errores no corregidos. Vida
restante: 95 % (cluster0), 95 % (cluster1), 86 % (cluster2, ~9 años).

| Adaptador | ID USB | Resultado en Pi 4 |
|---|---|---|
| Caja JMicron | `152d:0583` | Arranque USB falla; lecturas grandes cuelgan el controlador |
| Cable JMicron | `152d:0583` | Igual, y lecturas a 15 MB/s con errores |
| UGREEN / Realtek | `0bda:9201` | **Funciona**: UAS, 324 MB/s, SMART OK, arranque USB correcto |

Conclusiones:

- **No comprar JMicron** para el Pi 4. El UGREEN con Realtek RTL9201 funciona;
  ASMedia (`174c:…`) es la otra apuesta segura.
- `smartctl` **siempre** con `-d sat`. Sin ese flag el controlador xHCI muere y
  se recupera con unbind/bind de `0000:01:00.0`.
- Con PoE, `usb_max_current_enable=1` en `config.txt` (el firmware no detecta
  fuente de 3 A).

## Hallazgo clave: el clon no arranca, la imagen oficial sí

Clonar la SD al SSD con rsync (`scripts/clone-ssd.sh`) **no arranca por USB**:
el firmware carga el kernel, pero el kernel nunca monta la raíz (el
`Last mount time` del ext4 no avanza). Se probó con tres adaptadores, con y sin
initramfs, y con `rootdelay`; siempre se queda colgado.

Una **instalación limpia con la imagen oficial** (`raspios_lite_arm64`,
Trixie) sobre el mismo SSD y el mismo adaptador **sí arranca**. Es decir, el
problema estaba en el boot clonado, no en el hardware.

## Procedimiento que ha funcionado (cluster0)

```bash
# 1. Imagen oficial en el nodo (desde la SD)
curl -fsSL -o /var/tmp/rpios.img.xz \
  https://downloads.raspberrypi.com/raspios_lite_arm64/images/raspios_lite_arm64-2026-12-11/2026-12-11-raspios-trixie-arm64-lite.img.xz
sha256sum -c <(curl -fsSL ...img.xz.sha256)

# 2. Escribir en el SSD y expandir la raíz
xz -dc /var/tmp/rpios.img.xz | dd of=/dev/sda bs=4M conv=fsync
parted -s /dev/sda unit s resizepart 2 100%
e2fsck -f -y /dev/sda2 && resize2fs /dev/sda2

# 3. Configurar el primer arranque (montando sda1/sda2)
#    - cmdline.txt: root=PARTUUID del SSD + rootdelay=10 cgroup_enable=memory
#      cgroup_memory=1 (quitar el token "resize": ya expandimos a mano)
#    - config.txt: dtparam=audio=off, gpu_mem=16, dtparam=watchdog=on,
#      dtoverlay=disable-wifi, dtoverlay=disable-bt, usb_max_current_enable=1
#    - hostname cluster0, /etc/hosts con los tres nodos
#    - usuario ansible con la clave SSH actual y sudo NOPASSWD; ssh enabled
#    - BOOT_ORDER=0xf14 (USB primero, SD de reserva)

# 4. Arrancar del SSD y aplicar Fase 0
ansible-playbook ansible/playbooks/phase0.yml --limit cluster0 --tags base,sd,sysctl,unattended
ansible-playbook ansible/playbooks/phase0.yml --limit cluster0 --tags ssh,firewall,fail2ban
ansible-playbook ansible/playbooks/phase0.yml --limit cluster0 --tags pi

# 5. Instalar k3s y restaurar el estado
#    (backup + script + PVCs copiados desde la SD en /mnt/sd)
curl -sfL https://get.k3s.io | INSTALL_K3S_VERSION=v1.37.2+k3s1 \
  INSTALL_K3S_EXEC="server --tls-san 192.168.1.100" sh -
k3s-datastore-restore /var/backups/k3s/k3s-state-<fecha>.tar.gz --yes --new-host

# 6. Quitar mitigaciones de SD
#    homelab_root_on_ssd: true y phase0 --tags sd
```

La SD se queda puesta como reserva de arranque, pero con `k3s.service` y
`k3s-backup.*` enmascarados: si el SSD fallara, arranca un sistema sin plano de
control viejo (evita un estado desfasado con el mismo token/CA).

## Pendiente

- [x] Aplicar la HA de 3 servers (2026-12-12): `cluster-init` en cluster0 y
      unión de cluster1/2 como servers. Requiere 2379/2380 en UFW.
- [ ] Migrar cluster1 y cluster2 al SSD (instalación limpia o `rpi-clone`).
- [x] Sustituir el backup SQLite por snapshots de etcd (2026-12-12):
      `k3s etcd-snapshot save` + tar + rclone a R2.
- [ ] Probar restauración desde snapshot de etcd (cluster-reset).
- [ ] Revisar el PoE HAT (ventilador) si hace ruido.

## Clon con `rpi-clone` (cluster0)

Se hizo también un clon del sistema antiguo con `rpi-clone` (`sudo rpi-clone
sda -f -U`), que es la herramienta fiable para clonar el sistema **en marcha**
a otro disco. Funciona, con dos detalles:

- Deja **vacía la partición de boot** del destino (desmonta `/boot/firmware`
  del origen durante el clonado). Hay que copiarla después:
  `mount /dev/mmcblk0p1 /mnt/sdboot && mount /dev/sda1 /mnt/cb &&
  rsync -aHX /mnt/sdboot/ /mnt/cb/` y ajustar el `root=PARTUUID` del
  `cmdline.txt`.
- Si el nodo tenía `k3s.service` enmascarado con un enlace a `/dev/null`, el
  clon hereda el mask y al quitarlo se borra el unit: reinstalar k3s con el
  instalador (los datos de `/var/lib/rancher/k3s` se conservan).
