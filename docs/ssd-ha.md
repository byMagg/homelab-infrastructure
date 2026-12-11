# Sistema en SSD y alta disponibilidad

Estado: **preparado, sin aplicar**. Vive en la rama `feat/ssd-ha` hasta que
haya adaptador USB-SATA bueno y se pueda migrar en una ventana.

## Objetivo

1. Que la raíz del sistema viva en el SSD y la SD deje de ser disco de sistema
   (se retiran las mitigaciones de desgaste: journald en RAM y coredumps off).
2. Pasar de 1 server + 2 agentes a **3 servers con etcd embebido** (tolera 1
   nodo caído sin perder quórum).

## Hardware: lo que se ha verificado

Los tres SSD son **Kingston SV300S37A120G** (SandForce, 120 GB, usados). SMART
sano en los tres: 0 bloques retirados, 0 reasignados, 0 errores no corregidos.
Vida restante: 95 % (cluster0), 95 % (cluster1), 86 % (cluster2, ~9 años de
horas encendido).

| Adaptador | ID USB | Resultado en Pi 4 |
|---|---|---|
| Caja JMicron (la original) | `152d:0583` | Arranque USB **falla**; lecturas grandes acaban colgando el controlador USB |
| Cable JMicron (el segundo) | `152d:0583` | Igual, y además lecturas a 15 MB/s con errores |
| ASMedia (recomendado) | `174c:…` | Es el chip que funciona en Pi 4 (UGREEN ASM225CM/ASM1153E, StarTech, Sabrent) |

Conclusiones prácticas:

- **No comprar adaptadores JMicron** para el Pi 4: ni arrancan ni soportan bien
  UAS/TRIM. Con `smartctl` sin `-d sat` incluso tumban el controlador.
- El fallo de arranque no dependía de la configuración del clon: el firmware
  carga el kernel del SSD, pero el kernel no llega a ver el disco
  (`Last mount time` del ext4 no avanzaba).
- `smartctl` **siempre** con `-d sat`. Para recuperar el controlador USB tras
  un cuelgue: rebind de `0000:01:00.0` (ver `AGENTS.md`).

## Arranque: dos opciones

**A. 100 % USB (preferida).** Con adaptador ASMedia:
`BOOT_ORDER=0xf14` (USB primero, SD de reserva). El SSD tiene su propio
`/boot/firmware`, `fstab` y `cmdline.txt` apuntando a sus PARTUUID.

**B. Híbrido (plan B si el arranque USB no fuese fiable).** El firmware arranca
de la SD y la raíz vive en el SSD:

- `/boot/firmware` en la SD (solo kernel, initramfs y config).
- `cmdline.txt` de la SD: `root=PARTUUID=<ssd-root>`.
- `fstab` del SSD: `/boot/firmware` → PARTUUID de la **SD**.
- `BOOT_ORDER=0xf41` (SD primero). Nunca se cuelga por el USB.

En ambos casos, `homelab_root_on_ssd: true` activa journald persistente y
coredumps normales al aplicar `phase0.yml`.

## Runbook (cuando llegue el adaptador)

```bash
# 1. Comprobar chip y salud
sudo lsusb | grep 174c          # debe ser ASMedia
sudo smartctl -H -d sat /dev/sda

# 2. Clonar SD → SSD con scripts/clone-ssd.sh
#    Particiona MBR (512M FAT + resto ext4), rsync -aHAXx y reapunta
#    fstab/cmdline a los UUID nuevos. Para el híbrido, ver la sección
#    "Arranque: dos opciones".
sudo scripts/clone-ssd.sh

# 3. Arranque USB: BOOT_ORDER=0xf14 y reiniciar
sudo rpi-eeprom-config --edit   # BOOT_ORDER=0xf14

# 4. Verificar raíz y cluster
findmnt -no SOURCE /            # /dev/sda2
ansible-playbook ansible/playbooks/phase1.yml

# 5. Quitar mitigaciones de SD
#    homelab_root_on_ssd: true en group_vars/all.yml
ansible-playbook ansible/playbooks/phase0.yml --tags base,sd
```

## Migración a 3 servers

El inventario de la rama ya declara los tres nodos como `k3s_server`, con
`k3s_primary` = cluster0. Al ejecutar `phase1.yml`:

1. cluster0 escribe `/etc/rancher/k3s/config.yaml` con `cluster-init: true` y
   reinicia: k3s **migra el SQLite a etcd** (único cambio de datastore
   soportado).
2. cluster1 y cluster2 reciben el token en `/etc/rancher/k3s/join-token`, se
   desinstala el agente y se reinstalan como servers unidos al primario.

### Antes de ejecutarlo

- **Parar Argo CD** o poner las apps en pausa mientras se convierte el plano de
  control.
- **Copiar los PVC `local-path`** (AdGuard ×2 y Grafana en cluster0, Prometheus
  en cluster1). El desinstalador del agente borra `/var/lib/rancher/k3s`; el rol
  aparta `storage/` a `/var/backups/k3s/local-path-storage` y lo restaura, pero
  conviene tener copia aparte.
- Hacer un backup manual del datastore antes de empezar.

### Después

- **El backup de la Fase 7 deja de ser válido**: está hecho para SQLite. Con
  etcd hay que pasar a `k3s etcd-snapshot` (con `--etcd-s3` para R2). Pendiente.
- Revisar `cluster2`: 2 GB como votante de etcd va justo; no meterle cargas
  pesadas.
- El kubeconfig sigue apuntando a `192.168.1.100`; para HA de acceso haría
  falta una VIP (kube-vip). Fuera de alcance por ahora.

## Pendiente

- [ ] Sustituir el backup SQLite por snapshots de etcd + R2.
- [ ] VIP para el API (opcional).
- [ ] Probar restauración desde snapshot de etcd.
