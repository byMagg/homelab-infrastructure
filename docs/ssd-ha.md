# Sistema en SSD y alta disponibilidad

Estado (2026-12-12): **los tres nodos arrancan del SSD** y la **HA con 3
servers (etcd embebido) está aplicada**. journald persistente en los tres y
backup con snapshots de etcd a R2. Las SD siguen puestas como reserva de
arranque (`BOOT_ORDER=0xf14`); decisión 2026-12-13: se dejan.

cluster0 conserva el **sistema antiguo clonado con `rpi-clone`**; cluster1 y
cluster2 se reinstalaron con la imagen oficial. En cluster2 hizo falta forzar la
EEPROM (ver más abajo).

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
  INSTALL_K3S_EXEC="server --tls-san 192.168.1.99" sh -
k3s-datastore-restore /var/backups/k3s/k3s-state-<fecha>.tar.gz --yes --new-host

# 6. Quitar mitigaciones de SD
#    homelab_root_on_ssd: true y phase0 --tags sd
```

La SD se queda puesta como reserva de arranque, pero con `k3s.service` y
`k3s-backup.*` enmascarados: si el SSD fallara, arranca un sistema sin plano de
control viejo (evita un estado desfasado con el mismo token/CA).

## VIPs (keepalived)

Dos VIPs en la misma instancia de keepalived (VRRP, `eth0`):

- `kube_api_vip: 192.168.1.99` — API.
- `adguard_dns_vip: 192.168.1.100` — DNS (AdGuard). La Service
  `adguard-dns` la lleva como `externalIPs`; con `externalTrafficPolicy: Local`
  solo responde en el nodo que tiene el pod.
- Los nodos viven en **`.90`/`.91`/`.92`** (estáticos); `.100` quedó libre para la VIP de DNS.
  Prioridades: cluster0 150, cluster1 120, cluster2 100; `weight -60`.
- Health-checks: `VI_API` (`.99` y `.97`) usa `/usr/local/sbin/check-k3s-api`
  (`/healthz` con el cert cliente de k3s); `VI_DNS` (`.100`) es una instancia
  VRRP propia que usa `/usr/local/sbin/check-adguard-dns` y solo anuncia la VIP
  si el AdGuard local está `Ready` y acepta TCP 53. Así `.100` no vuelve a un
  nodo antes de que su pod de AdGuard esté listo (con
  `externalTrafficPolicy: Local` no habría endpoint local). Failover ~6 s.
- UFW permite VRRP (proto 112) desde la LAN. Reserva `.90`–`.92` fuera del
  DHCP del router y usa `.97`/`.99`/`.100` como VIPs.
- El kubeconfig apunta a `https://192.168.1.99:6443`.

Probado: parar k3s en el nodo con la VIP mueve `.99` y `.100` juntas.

## Plan de direccionamiento (router)

- Nodos: `.90`/`.91`/`.92` (estáticos).
- VIPs: `.97` Ingress, `.99` API, `.100` DNS.
- Pool DHCP: `.110`–`.199`; excluir `.90`–`.92` y `.97`/`.99`/`.100`.
- DNS del router: `.100` (solo IPv4).

## Pendiente

- [x] Aplicar la HA de 3 servers (2026-12-12): `cluster-init` en cluster0 y
      unión de cluster1/2 como servers. Requiere 2379/2380 en UFW.
- [x] Migrar cluster1 y cluster2 al SSD (2026-12-12, instalación limpia).
- [x] Backup de etcd (2026-12-12): `k3s etcd-snapshot save` + tar + rclone a R2.
- [x] VIP del API (keepalived) y kubeconfig por la VIP.
- [x] Métricas de etcd (`etcd-expose-metrics` :2381) y alertas.
- [x] PDBs de adguard, grafana, prometheus, alertmanager y argocd-server.
- [x] Backup semanal de PVC local-path a R2 (fase 7b).
- [x] Drill: snapshot validado y reinicio de cluster0 sin perder el API.
- [ ] Drill de **restauración** real de etcd (`--cluster-reset`) en una ventana.
      Procedimiento listo en `docs/runbooks.md`; **no ejecutado** todavía.
- [x] HA de AdGuard (2026-12-12): StatefulSet de 3 réplicas (una por nodo),
      PVC `conf`/`work` por pod, `adguardhome-sync` cada 10 min y VIP `.100`
      con `externalTrafficPolicy: Local`.

## Backup de PVCs y drills

- **PVCs**: rol `pvc_backup` en los tres nodos; tar semanal (domingo 04:00) a
  `/var/backups/k3s-pvc` y R2 en `<folder>/pvc/<host>/` (21 días). cluster0
  ~12 MB (AdGuard+Grafana), cluster1 ~700 MB (Prometheus), cluster2 sin PVCs.
- **Snapshot de etcd**: validado con `etcdctl snapshot status` (revisión 65912,
  4057 claves, 14 MB).
- **VIP**: parar k3s en cluster0 mueve la VIP a cluster1 en ~6 s y el API sigue
  por `192.168.1.99`; al recuperar vuelve a cluster0.
- **Caos**: reinicio completo de cluster0 → vuelve en 115 s, 3 nodos `Ready`,
  12 apps `Synced` y VIP de vuelta en cluster0.

## Forzar `BOOT_ORDER` cuando el firmware lo ignora (cluster2)

En cluster2, `rpi-eeprom-config --apply` consumía `recovery.bin` sin escribir la
config: el firmware solo reescribe la EEPROM cuando **cambia la versión** del
bootloader. Además, la salida de `rpi-eeprom-config` va **rellena de NUL**, así
que un `echo >>` deja el `BOOT_ORDER` detrás de los NUL y no se aplica. Lo que
funcionó:

```bash
# config limpia (sin NUL ni líneas vacías) + BOOT_ORDER
rpi-eeprom-config | tr -d '\000' | sed '/^$/d' > /root/eeprom.conf
echo 'BOOT_ORDER=0xf14' >> /root/eeprom.conf
# imagen del bootloader (misma versión) con la config y timestamp nuevo
rpi-eeprom-config --config /root/eeprom.conf --out /tmp/e.bin -t "$(date +%s)" \
  /lib/firmware/raspberrypi/bootloader-2711/default/pieeprom-2026-11-17.bin
# forzar (permite downgrade de versión)
RPI_EEPROM_ALLOW_DOWNGRADE=1 rpi-eeprom-update -d -f /tmp/e.bin
# reiniciar con la SD fuera para que el firmware lea el recovery.bin del SSD
```

Si el nodo no está en el cluster por un miembro de etcd huérfano
(`duplicate node name`), se quita con `etcdctl member remove` y, si su
`server/db/etcd` local quedó corrupto, se borra y deja que reentre.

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
