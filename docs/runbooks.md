# Runbooks operativos

Procedimientos para lo que no se arregla con un `git push`. Los **drills están
preparados pero no ejecutados** (2026-12-13): se lanzan en una ventana.

Convenciones:

- Nodos: `cluster0` `.90` (primario), `cluster1` `.91`, `cluster2` `.92`.
- VIPs: API `.99`, DNS `.100`, Ingress `.97` (keepalived).
- k3s con **etcd embebido** en los tres (quórum 2 de 3) y raíz en SSD.
- Ejecuta desde la raíz del repo y con `export KUBECONFIG=~/.kube/homelab.yaml`.
- El backup de etcd vive en `cluster0` (`/var/backups/k3s`, timer 03:15).

Índice:

1. [Restauración de etcd (drill)](#1-restauración-de-etcd-drill)
2. [Upgrade de k3s (drill)](#2-upgrade-de-k3s-drill)
3. [Nodo caído o reinstalado](#3-nodo-caído-o-reinstalado)
4. [VIPs y DNS](#4-vips-y-dns)
5. [AdGuard: réplicas, sync y contraseña](#5-adguard-réplicas-sync-y-contraseña)
6. [Sealed Secrets](#6-sealed-secrets)
7. [PVC local-path](#7-pvc-local-path)
8. [Verificación periódica](#8-verificación-periódica)

---

## 1. Restauración de etcd (drill)

**Estado:** preparado, **pendiente de lanzar** en una ventana.
**Impacto:** el cluster entero se reinicia. API, DNS, Ingress y apps caen
mientras dura; el DNS de la casa deja de resolver.
**Duración estimada:** 20–40 min.
**Pérdida de datos:** todo lo posterior al snapshot restaurado (por eso se hace
justo después del backup de las 03:15).

### 1.1. Antes de empezar

Fuerza un backup fresco y compruébalo:

```bash
ssh ansible@192.168.1.90 'sudo /usr/local/sbin/k3s-datastore-backup'
ssh ansible@192.168.1.90 'sudo ls -lh /var/backups/k3s | tail -5'
```

Si vas a restaurar una copia descargada de R2, baja también el `.sha256` (el
script lo exige). Elige el archivo y valida el checksum (el script lo comprueba
otra vez al restaurar):

```bash
ARCH=/var/backups/k3s/k3s-state-<FECHA>.tar.gz
ssh ansible@192.168.1.90 "sudo sh -c 'echo \"\$(cat $ARCH.sha256)  $ARCH\" | sha256sum -c -'"
```

Para los comandos de `etcdctl`, si no está instalado: `sudo apt install
etcd-client`.

Apunta el estado actual (para comparar después):

```bash
kubectl get nodes -o wide
kubectl -n argocd get applications
kubectl get pv -o wide
ssh ansible@192.168.1.90 'T=/var/lib/rancher/k3s/server/tls/etcd; sudo env ETCDCTL_API=3 etcdctl --endpoints=https://127.0.0.1:2379 --cacert $T/server-ca.crt --cert $T/client.crt --key $T/client.key member list -w table'
```

### 1.2. Restauración

1. Para k3s y los pods en los **tres** nodos:

   ```bash
   for h in 192.168.1.90 192.168.1.91 192.168.1.92; do
     ssh ansible@$h 'sudo /usr/local/bin/k3s-killall.sh'
   done
   ```

   Con k3s ya parado, guarda el datastore actual de `cluster0` por si hay que
   volver atrás (es una copia consistente porque no hay escrituras):

   ```bash
   ssh ansible@192.168.1.90 'sudo cp -a /var/lib/rancher/k3s/server/db /var/backups/k3s/db-pre-drill-$(date +%F-%H%M)'
   ```

2. En `cluster0`, restaura el snapshot (para k3s, resetea etcd y lo arranca):

   ```bash
   ssh ansible@192.168.1.90 "sudo /usr/local/sbin/k3s-datastore-restore $ARCH --yes"
   ```

   Verás el aviso de que, en HA, hay que borrar la base de los otros servers.

3. Espera a que `cluster0` responda:

   ```bash
   ssh ansible@192.168.1.90 'sudo k3s kubectl get nodes'
   ```

4. En `cluster1` y `cluster2`, uno a uno: borra **todo** el directorio `db` y
   arranca. Es lo que indica k3s para que se reúnan al etcd restaurado:

   ```bash
   ssh ansible@192.168.1.91 'sudo rm -rf /var/lib/rancher/k3s/server/db && sudo systemctl start k3s'
   # espera a que cluster1 esté Ready antes de tocar cluster2
   ssh ansible@192.168.1.92 'sudo rm -rf /var/lib/rancher/k3s/server/db && sudo systemctl start k3s'
   ```

   No hace falta volver a unir nada a mano: el `config.yaml` de cada secundario
   sigue apuntando al primario y el token es el mismo.

### 1.3. Verificación

```bash
kubectl get nodes -o wide
kubectl -n argocd get applications          # todo Synced/Healthy
kubectl get pods -A | grep -vE 'Running|Completed'

ssh ansible@192.168.1.90 'T=/var/lib/rancher/k3s/server/tls/etcd; sudo env ETCDCTL_API=3 etcdctl --endpoints=https://127.0.0.1:2379 --cacert $T/server-ca.crt --cert $T/client.crt --key $T/client.key member list -w table'
nslookup adguard.homelab.home.arpa 192.168.1.100
curl -fsS https://dbarroso.dev/live/healthz
```

Comprueba también:

- Las VIPs vuelven a su sitio: `ip -4 addr show eth0 | grep 192.168.1.9`.
- AdGuard: 3 pods `Ready` y el sync en `Sync done`.
- PVCs: `kubectl get pvc -A` en `Bound`.
- Backup: `systemctl list-timers k3s-backup.timer` y un backup nuevo tras
  validar (`k3s-datastore-backup`).

### 1.4. Si falla

- **No borres** la copia `db-pre-drill-*` de `cluster0` hasta que todo esté
  validado.
- Si el snapshot no arranca, repite la restauración con otro snapshot o vuelve
  al `db-pre-drill-*` de `cluster0` (contiene el datastore completo): para k3s,
  mueve el `db` actual y pon el copiado en su sitio; después vuelve a borrar el
  `db` de los secundarios y arráncalos para que se reúnan.
- Si un secundario no se une (`duplicate node name found`), mira la sección 3
  (miembro huérfano).

### 1.5. Después del drill

- Anota tiempos reales (caída total, vuelta de nodos, de apps y de DNS).
- Deja constancia en `docs/ssd-ha.md` de que el drill se hizo y con qué
  snapshot.
- Elimina las copias temporales cuando ya no hagan falta.

---

## 2. Upgrade de k3s (drill)

**Estado:** preparado, **pendiente de lanzar**.
**Procedimiento detallado:** [`docs/actualizaciones.md`](actualizaciones.md#2-upgrade-de-k3s-manual).

Resumen y comprobaciones que no hay que saltarse:

1. Ventana sin cambios pendientes, repo al día y backup fresco (sección 1.1).
2. Fija la versión nueva en `ansible/inventory/production/group_vars/all.yml`
   (`k3s_version`). Un minor por vez.
3. Orden: **cluster1 → cluster2 → cluster0**. Nunca dos servers a la vez
   (quórum).
4. En cada server: `sudo systemctl stop k3s`, instalar la versión nueva con el
   instalador oficial, `sudo systemctl start k3s`, esperar `Ready` y comprobar
   etcd antes de pasar al siguiente.
5. No se drena: los PVC `local-path` no se pueden mover y no hace falta.
6. Al terminar: `ansible-playbook ansible/playbooks/phase1.yml`,
   `ansible-playbook ansible/playbooks/verify.yml`, backup nuevo y comprobar
   DNS/Ingress/Argo.
7. Vuelta atrás: reinstalar la versión anterior y restaurar el snapshot
   (sección 1). k3s no soporta downgrade del datastore.

Criterio de éxito del drill: los tres nodos con la misma versión, 3 miembros de
etcd `started`, 13 apps `Synced`, DNS `.100` e Ingress `.97` respondiendo, y el
timer de backup activo en `cluster0`.

---

## 3. Nodo caído o reinstalado

### 3.1. Un server no responde

Con 3 servers, el cluster sigue con 2 (quórum). **No reinicies los otros** para
“arreglarlo”.

```bash
kubectl get nodes
kubectl -n argocd get applications
ssh ansible@192.168.1.90 'T=/var/lib/rancher/k3s/server/tls/etcd; sudo env ETCDCTL_API=3 etcdctl --endpoints=https://127.0.0.1:2379 --cacert $T/server-ca.crt --cert $T/client.crt --key $T/client.key member list -w table'
```

- Si vuelve solo: `systemctl status k3s`, `journalctl -u k3s -n 100`, y espera
  a `Ready`. Comprueba que su miembro de etcd está `started`.
- Si está apagado o hay que reinstalarlo: sigue con 3.2.

### 3.2. Reinstalar un server

1. Flashea la imagen oficial, arranca del SSD y ejecuta `bootstrap.yml` como
   `admin` (crea el usuario `ansible`).
2. Ajusta `ansible/inventory/production/hosts.yml` si cambia la IP y lanza
   `ansible-playbook ansible/playbooks/phase1.yml --limit <nodo>`.
3. Si el nodo tenía datos viejos de etcd, el join falla con `duplicate node
   name found`. Quita el miembro huérfano desde otro server:

   ```bash
   ssh ansible@192.168.1.90 'T=/var/lib/rancher/k3s/server/tls/etcd; sudo env ETCDCTL_API=3 etcdctl --endpoints=https://127.0.0.1:2379 --cacert $T/server-ca.crt --cert $T/client.crt --key $T/client.key member list -w table'
   ssh ansible@192.168.1.90 'T=/var/lib/rancher/k3s/server/tls/etcd; sudo env ETCDCTL_API=3 etcdctl --endpoints=https://127.0.0.1:2379 --cacert $T/server-ca.crt --cert $T/client.crt --key $T/client.key member remove <ID>'
   ```

   Si el `db/etcd` local del nodo quedó corrupto tras reinicios a mitad del
   join (panic de raft), bórralo y deja que reentre:

   ```bash
   ssh ansible@192.168.1.92 'sudo systemctl stop k3s && sudo rm -rf /var/lib/rancher/k3s/server/db/etcd && sudo systemctl start k3s'
   ```

4. Revisa etiquetas y taints (`k3s_node_labels`/`k3s_node_taints` en
   `hosts.yml`) y que el nodo quede `Ready`.

> Si cambian IPs o `tls-san`, vuelve a aplicar `phase1.yml` en **todos** los
> nodos: el `config.yaml` de cada uno se renderiza con las IPs del inventario.

---

## 4. VIPs y DNS

### 4.1. Comprobar quién tiene las VIPs

```bash
for h in 192.168.1.90 192.168.1.91 192.168.1.92; do
  ssh ansible@$h 'echo "$(hostname): $(ip -4 addr show eth0 | grep -o "192.168.1.9[0-9]" | tr "\n" " ")"'
done
```

Prioridades VRRP: cluster0 150, cluster1 120, cluster2 100. La VIP del API
`.99`, la de DNS `.100` y la de Ingress `.97` se mueven juntas cuando falla el
health-check (`/usr/local/sbin/check-k3s-api`).

- Si una VIP no aparece en ningún nodo: `systemctl status keepalived` en los
  tres, y revisa que UFW permita VRRP (proto 112) desde la LAN.
- Para forzar el movimiento: para keepalived en el nodo que la tiene
  (`sudo systemctl stop keepalived`); vuelve solo si lo arrancas.

### 4.2. DNS no resuelve

```bash
kubectl -n adguard get pods -o wide
kubectl -n adguard get endpoints adguard-dns
kubectl -n adguard logs deploy/adguard-sync --tail=20
```

El Service `adguard-dns` usa `externalTrafficPolicy: Local`: el nodo con la
VIP `.100` atiende con **su** AdGuard local. Si el pod de ese nodo no está
`Ready`, el DNS se queda sin endpoints aunque los otros dos estén sanos.

---

## 5. AdGuard: réplicas, sync y contraseña

### 5.1. Cómo está montado

- StatefulSet de 3 réplicas (`adguard-0`, `adguard-1`, `adguard-2`), una por
  nodo, con PVC `conf` y `work` propios.
- `adguard-1` (cluster0) es el **origen** del sync y el pod al que apunta la UI
  (`adguard-web`). Los otros dos son réplicas.
- `adguardhome-sync` copia la config del origen a `adguard-0` y `adguard-2`
  cada 10 min. Las **estadísticas no se sincronizan**: son por instancia.
- La config inicial sale del SealedSecret `adguard-config` solo cuando el PVC
  está vacío.

### 5.2. Cambiar la contraseña de admin

La contraseña **no está en Git** (solo su hash bcrypt dentro del SealedSecret).
Para cambiarla:

1. Entra en `https://adguard.homelab.home.arpa` (UI de `adguard-1`) y cámbiala
   desde *Configuración → Usuarios*.
2. Espera al sync (≤10 min) o fuerza una pasada:
   `kubectl -n adguard rollout restart deploy/adguard-sync`.
3. Comprueba que las tres instancias tienen el mismo hash:

   ```bash
   for p in adguard-0 adguard-1 adguard-2; do
     echo -n "$p: "
     kubectl -n adguard exec "$p" -- sh -c "grep -A2 '^users:' /opt/adguardhome/conf/AdGuardHome.yaml | grep password"
   done
   ```

4. **Re-sella** `adguard-config` con la config actual del origen y commitea:

   ```bash
   kubectl -n adguard exec adguard-1 -- cat /opt/adguardhome/conf/AdGuardHome.yaml > /tmp/AdGuardHome.yaml
   kubectl -n adguard create secret generic adguard-config \
     --from-file=AdGuardHome.yaml=/tmp/AdGuardHome.yaml \
     --dry-run=client -o yaml \
     | kubeseal --controller-name sealed-secrets-controller \
         --controller-namespace sealed-secrets --format yaml \
       > kubernetes/apps/adguard/adguard-config-sealed.yaml
   git add kubernetes/apps/adguard/adguard-config-sealed.yaml
   git commit -m "chore(adguard): re-sellar config tras cambio de contraseña"
   ```

   `kubeseal` debe ser `v0.41.2` (la misma versión que el controller).

**Qué implica no re-sellar:** todo sigue funcionando hasta que un PVC se
recrea o se restaura una copia antigua. En ese momento el pod se siembra desde
el SealedSecret y la contraseña vuelve a la vieja. El hash bcrypt no se puede
“leer” para recuperar la contraseña; si se pierde, hay que resetearla editando
la config del origen (o re-sembrando) y dejar que el sync la propague.

**Usuario `sync`:** es independiente del admin y lo usa `adguardhome-sync`. No
lo cambies desde la UI; si lo haces, el sync falla y hay que re-sellar
`adguard-sync-sealed.yaml` con la nueva contraseña.

---

## 6. Sealed Secrets

- La clave privada del controller está **fuera del repo**, en
  `~/.config/homelab/sealed-secrets-key.yaml`. Sin ella, todos los
  `SealedSecret` son indescifrables: guárdala como un backup más.
- El controller **no adopta** un `Secret` creado a mano: bórralo y espera a que
  lo recree.
- El cifrado está atado a **namespace + nombre**: al mover o renombrar un
  SealedSecret hay que volver a sellarlo.
- Comprobar que el controller está sano:

  ```bash
  kubectl -n sealed-secrets get pods
  kubectl -n sealed-secrets get secret -l sealedsecrets.bitnami.com/sealed-secrets-key
  ```

- Si hay que rotar la clave: haz copia de la actual, sigue el procedimiento del
  proyecto y vuelve a sellar todos los secretos. No borres la clave vieja hasta
  que todo esté descifrando.

---

## 7. PVC local-path

Los PVC **no están dentro del snapshot de etcd**. Se copian aparte cada domingo
a las 04:00 (`k3s-pvc-backup.timer`, 21 días en R2).

Para restaurar uno:

1. Identifica el nodo y la ruta:

   ```bash
   kubectl get pv
   kubectl -n <ns> get pvc <pvc> -o jsonpath='{.spec.volumeName}{"\n"}'
   ```

   La ruta es `/var/lib/rancher/k3s/storage/<volumeName>_<ns>_<pvc>` en el nodo
   donde vive el PV.

2. Para el workload (scale a 0 o borra el pod) para que no escriba durante la
   restauración.
3. Descarga el tar de R2 y extrae en la ruta del PV en ese nodo
   (`sudo tar -xzf ... -C <ruta>`), respetando propietario y permisos.
4. Vuelve a arrancar el workload y comprueba los datos.

No restaures Prometheus o Grafana con el pod corriendo: el WAL y la base de
Grafana quedarían inconsistentes.

---

## 8. Verificación periódica

Mensual o tras un cambio grande:

```bash
kubectl get nodes -o wide
kubectl -n argocd get applications
kubectl get pods -A | grep -vE 'Running|Completed'
curl -fsS https://dbarroso.dev/live/healthz

# backup y snapshots
ssh ansible@192.168.1.90 'sudo ls -lh /var/backups/k3s | tail -5; sudo k3s etcd-snapshot list'
ssh ansible@192.168.1.90 'systemctl list-timers k3s-backup.timer'

# hardware
for h in 192.168.1.90 192.168.1.91 192.168.1.92; do
  ssh ansible@$h 'echo "$(hostname) $(vcgencmd get_throttled)"; df -h / | tail -1; [ -f /var/run/reboot-required ] && cat /var/run/reboot-required.pkgs'
done

# SMART (siempre con -d sat; sin ese flag el controlador xHCI puede morir)
ssh ansible@192.168.1.90 'sudo smartctl -d sat -H /dev/sda'   # el dispositivo puede variar
```

Revisa también que Alertmanager no tenga alertas activas y que el último
backup tenga menos de 24 h (`k3s_backup_last_success_timestamp_seconds`).
