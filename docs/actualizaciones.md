# Actualizaciones: qué es automático y qué no

Hay cuatro relojes distintos en el homelab. Tres son automáticos:

| Qué | Cuándo | Cómo | ¿Reinicio? |
|---|---|---|---|
| Parches de seguridad de Debian | Diario, de madrugada | `unattended-upgrades` | No automático |
| EEPROM / firmware | Al aplicar `--tags pi` | Ansible | Sí |
| k3s (binario y charts empaquetados) | Manual | instalador de k3s | Sí, uno a uno |
| Manifiestos de Kubernetes | ~3 min tras `git push` | Argo CD | Rollout automático |
| Imágenes de las apps | Semanal | Renovate (automerge patch/minor/digest/pin) | Rollout automático |
| Tag del portfolio | ~2 min tras el build | Image Updater | Rollout automático |
| Argo CD | PR semanal | Renovate (merge manual) | Sí, sus pods |
| Sealed Secrets | PR semanal | Renovate (merge manual) | Sí, sus pods |
| Backup del datastore | Diario a las 03:15 | `k3s-backup.timer` | No |

Lo que **no** existe: auto-merge de cambios mayores, de k3s, de Argo CD ni de
Sealed Secrets; auto-upgrade de k3s, auto-reboot, salto de versión mayor de
Debian ni actualización automática de Argo CD (Renovate abre el PR del tag; el
sync lo hace Argo).

## 1. Nodos: `unattended-upgrades`

Configurado por el tag `unattended` del rol `common`
(`ansible/roles/common/tasks/main.yml`):

- `unattended-20auto-upgrades.j2` activa la actualización diaria de listas y la
  instalación de upgrades; `AutocleanInterval` es de 7 días.
- `unattended-99-homelab.j2` desactiva el reinicio automático, borra kernels y
  dependencias viejas y apaga el log a syslog.
- Corre con los timers de APT (`apt-daily.timer` / `apt-daily-upgrade.timer`):
  **una vez al día, de madrugada y con retardo aleatorio**.
- La política de orígenes sigue siendo la del sistema
  (`/etc/apt/apt.conf.d/50unattended-upgrades`, no la gestiona Ansible): por
  defecto **solo el origen de seguridad de Debian**. El repo `raspberrypi`
  (kernel y firmware) y el firmware de la EEPROM **no** entran por aquí.

Un kernel nuevo se instala pero **no se activa hasta reiniciar**. Comprobación:

```bash
cat /var/run/reboot-required 2>/dev/null
cat /var/run/reboot-required.pkgs 2>/dev/null
uname -r
dpkg -l 'linux-image-*' | awk '/^ii/{print $2}'
tail -20 /var/log/unattended-upgrades/unattended-upgrades.log
```

Ritmo recomendado: **reiniciar una vez al mes** (o cuando toque un kernel de
seguridad). journald es persistente en los tres nodos (raíz en SSD), así
que los logs sobreviven al reinicio.

### EEPROM

El rol `pi` comprueba `rpi-eeprom-update` y aplica `rpi-eeprom-update -a` si hay
`UPDATE AVAILABLE`, pero solo **cuando lanzas el playbook**:

```bash
ansible-playbook ansible/playbooks/phase0.yml --tags pi
```

Si aplica algo, hay que reiniciar. No hay timer para esto.

## 2. Upgrade de k3s (manual)

Procedimiento de referencia: [`docs/runbooks.md`](runbooks.md#2-upgrade-de-k3s-drill).

Restricciones del cluster que mandan en el procedimiento:

- **Tres servers** (`cluster0`, `cluster1`, `cluster2`) con **etcd embebido**
  (HA, quórum 2 de 3) y raíz en SSD. Sube **un server cada vez** y espera a que
  vuelva `Ready` antes del siguiente; nunca pares dos a la vez.
- **No drenes un server con PVC `local-path`**: AdGuard (cluster0) y sus PVC, y
  los de Grafana y Prometheus, no pueden reprogramarse en otro nodo; AdGuard
  dejaría el DNS de la casa sin endpoints. En un upgrade de server no hace
  falta drenar: se para y arranca k3s.
- El portfolio tiene 3 réplicas y `maxUnavailable: 1`, así que sus pods se
  reparten entre los nodos.
- Kubernetes admite un kubelet hasta 3 minor por detrás del API server, pero
  **sube un minor por vez** (1.37 → 1.38 → 1.39), no de golpe.
- El rol `k3s` **no actualiza**: el instalador usa `creates:
  /usr/local/bin/k3s`, así que reejecutar `phase1.yml` con otra versión no hace
  nada. El upgrade se lanza a mano con el instalador oficial; después Ansible
  reconcilia etiquetas, taints y unidades.

### 2.1. Preparación

Elige una ventana sin cambios pendientes y con el repo al día. No lo hagas
justo antes de las 03:15 (backup) ni mientras Argo esté sincronizando.

```bash
cd ~/workspaces/homelab-infrastructure
git pull
kubectl get nodes -o wide
kubectl get pods -A --field-selector=status.phase!=Running
kubectl -n argocd get applications
kubectl get pv -o wide      # confirma en qué nodo vive cada PVC local-path
```

Fuerza un backup justo antes (y comprueba que está):

```bash
ansible cluster0 -b -m command -a /usr/local/sbin/k3s-datastore-backup
ansible cluster0 -b -m shell -a 'ls -lh /var/backups/k3s | tail -3'
```

Apunta la versión actual y el archivo de backup: son el punto de vuelta.

```bash
ansible cluster0 -b -m shell -a '/usr/local/bin/k3s --version'
```

Lee las notas de la release de k3s antes de seguir (cambios en Traefik,
ServiceLB o local-path van dentro del binario y se actualizan con él).

### 2.2. Fijar la versión nueva

Edita `ansible/inventory/production/group_vars/all.yml`:

```yaml
k3s_version: v1.38.x+k3s1
```

No cambies nada más. La versión de `group_vars` manda sobre el README y AGENTS.

### 2.3. Servidor (`cluster0`)

El instalador actualiza en sitio. El `tls-san` (nodos + VIP `.99`) vive en
`/etc/rancher/k3s/config.yaml`, así que no hace falta pasarlo por parámetro:

```bash
ssh ansible@192.168.1.90
sudo -i
curl -sfL https://get.k3s.io | \
  INSTALL_K3S_VERSION=v1.38.x+k3s1 \
  INSTALL_K3S_SKIP_START=true sh -
systemctl start k3s
```

Espera a que vuelva (~1 min). Comprueba:

```bash
/usr/local/bin/k3s --version
systemctl cat k3s | grep ExecStart      # debe ser `server`, sin flags
grep -A6 'tls-san' /etc/rancher/k3s/config.yaml
systemctl status k3s --no-pager
kubectl get nodes
```

Durante el reinicio es normal que Argo CD marque las apps `Unknown` unos
segundos, que Cloudflare Tunnel reconecte y que el DNS tenga un hueco. No
toques nada hasta que `kubectl get nodes` responda.

### 2.4. Servidores (`cluster1`, después `cluster2`)

Los tres nodos son **servers con etcd embebido**; ya no hay agentes. Sube uno a
la vez y espera a que vuelva `Ready` (quórum 2 de 3). No se drena: los PVC
`local-path` no se pueden mover y el nodo se para entero.

Primero comprueba dónde están las réplicas y los PVC:

```bash
kubectl get pods -A -o wide | grep -E 'cluster1|cluster2'
kubectl get pv -o wide
```

En el nodo (por SSH):

```bash
ssh ansible@192.168.1.91
sudo systemctl stop k3s
curl -sfL https://get.k3s.io | \
  INSTALL_K3S_VERSION=v1.38.x+k3s1 \
  INSTALL_K3S_SKIP_START=true sh -
sudo systemctl start k3s
```

El instalador **mantiene** `/etc/rancher/k3s/config.yaml` (servidor,
`token-file`, `node-ip` y `tls-san`); no pases `K3S_URL`/`K3S_TOKEN`, eso es
solo para agentes. Comprueba que el unit sigue siendo `server`:

```bash
systemctl cat k3s | grep ExecStart
systemctl status k3s --no-pager
kubectl get nodes
```

Espera a `Ready` antes de pasar al siguiente. Repite en `cluster2` y deja
`cluster0` para el final (es el que tiene las VIPs y el backup).

Al terminar, reaplica Ansible para reconciliar etiquetas, taints y el estado
esperado (el instalador no vuelve a correr por el `creates`, así que es seguro):

```bash
ansible-playbook ansible/playbooks/phase1.yml
ansible-playbook ansible/playbooks/verify.yml
```

### 2.5. Verificación

```bash
kubectl get nodes -o wide                       # misma versión en los tres
kubectl get pods -A | grep -vE 'Running|Completed'
kubectl -n argocd get applications              # todo Synced/Healthy
systemctl list-timers k3s-backup.timer          # sigue programado
nslookup adguard.homelab.home.arpa 192.168.1.100
nslookup dbarroso.dev 192.168.1.100
curl -fsS https://dbarroso.dev/live/healthz
```

Y en `cluster0`, comprueba que no quedó un reinicio pendiente de la fase 0:

```bash
[ -f /var/run/reboot-required ] && cat /var/run/reboot-required.pkgs
```

### 2.6. Si sale mal: vuelta atrás

k3s **no soporta downgrade** del datastore entre versiones con migraciones de
esquema. La vuelta atrás es reinstalar el binario antiguo y restaurar el backup
tomado en 2.1. Se pierde lo que haya cambiado desde ese backup.

En `cluster0`:

```bash
sudo systemctl stop k3s
curl -sfL https://get.k3s.io | \
  INSTALL_K3S_VERSION=v1.37.2+k3s1 \
  INSTALL_K3S_SKIP_START=true sh -
sudo /usr/local/sbin/k3s-datastore-restore \
  /var/backups/k3s/k3s-state-<FECHA>.tar.gz --yes
```

El script arranca k3s al final, pero **no conserva** el datastore anterior:
antes de restaurar, copia `/var/lib/rancher/k3s/server/db` a
`/var/backups/k3s/db-pre-drill-<fecha>` (ver `docs/runbooks.md`). No borres esa
copia hasta validar el cluster.

En los servers: para k3s, instala la versión antigua con el mismo comando de
2.4 y arranca (sin drenar). Espera a que vuelva `Ready` antes del siguiente.
Después devuelve `k3s_version` en `group_vars` a la versión que quedó instalada.

## 3. Aplicaciones: Argo CD

- Cualquier push a `main` que toque `kubernetes/apps/**` se aplica solo:
  polling cada **~3 min**, `automated + prune + selfHeal`.
- Un `kubectl edit` a mano se revierte en el siguiente ciclo. El estado deseado
  es Git, no el cluster.
- Las imágenes están **pineadas en Git**. Renovate abre un PR con el tag nuevo
  (`kubernetes/apps/<app>/*.yaml`); si es patch/minor/digest se auto-mergea,
  si es mayor lo fusionas tú. Al entrar en `main`, Argo despliega.
- Excepción: el **portfolio**. `argocd-image-updater` mira GHCR cada ~2 min y
  parchea `spec.source.kustomize.images` de la Application. Ese tag vive en el
  cluster y el app-of-apps lo ignora (`ignoreDifferences`). No lo edites a mano.
- **Argo CD** se autogestiona: la Application `argocd` sincroniza
  `kubernetes/apps/argocd`, cuya base remota es el `install.yaml` del tag
  fijado. Para actualizarlo, fusiona el PR de Renovate (o cambia el tag a
  mano): Argo aplica su propio manifiesto y reinicia sus componentes. No se
  reaplica nada con `kubectl`.
- `sealed-secrets` y `kubeseal` deben ir **a la par**: si subes el controller,
  sube también la versión de `kubeseal` que uses en el portátil.

## 4. Imágenes: Renovate (semanal, con automerge selectivo)

Desde 2026-11-24 el repo tiene:

- `renovate.json`: qué vigila y con qué política.
- `.github/workflows/renovate.yml`: lunes a las 04:00 UTC (05:00/06:00 en
  Madrid) y `workflow_dispatch` para lanzarlo a mano.

Renovate **no despliega nada**: abre PRs contra `main`. Al fusionarlos, Argo CD
hace el rollout en ~3 min.

Auto-merge (dentro de la ejecución semanal del lunes):

- **Sí**: imágenes de apps (`matchDatasources: docker`) con actualización
  `patch`, `minor`, `digest` o `pin`. Requieren 3 días de antigüedad
  (`minimumReleaseAge`); como solo hay timestamps fiables en Docker Hub,
  `minimumReleaseAgeBehaviour: timestamp-optional` deja pasar las de GHCR/Quay
  con un aviso. `platformAutomerge` sigue en `false`: mergea Renovate vía API.
  `internalChecksAsSuccess: true` hace que el único check (el
  `renovate/stability-days`) cuente como verde; sin él Renovate lo excluye por
  ser suyo y se queda esperando checks que con `GITHUB_TOKEN` nunca llegan.
  `rebaseWhen: conflicted` evita que cada merge deje las demás ramas atrasadas,
  las rebase y reinicie su check (con el valor por defecto solo se auto-fusiona
  una PR por ejecución).
- **No**: `major` (etiquetados `major`), `k3s_version`, Argo CD
  (`argoproj/argo-cd`) y Sealed Secrets (`/sealed-secrets/`). Esos siguen
  siendo revisión y merge manuales.
- **GitHub Actions** sigue deshabilitado: con `GITHUB_TOKEN` no se pueden
  modificar workflows.

### Qué cubre

- Todos los `image:` de `kubernetes/apps/**` (AdGuard, cloudflared, Homepage,
  Prometheus, Grafana, Alertmanager, kube-state-metrics, node-exporter, Radar,
  sealed-secrets y el `node:22-alpine` del observatorio).
- `k3s_version` en `ansible/inventory/production/group_vars/all.yml`.
- El tag de Argo CD en la base remota de
  `kubernetes/apps/argocd/kustomization.yaml` (la Application `argocd` aplica
  el `install.yaml` de ese tag).

### Qué no cubre (a propósito)

| Qué | Por qué |
|---|---|
| `kubernetes/apps/portfolio/**` | Lo gobierna Image Updater (ver abajo) |
| `kubernetes/apps/image-updater/**` | La imagen y los CRD son una unidad; se suben juntos a mano |
| Acciones de GitHub | Con `GITHUB_TOKEN` no se pueden modificar workflows; son dos y se suben a mano |
| Ejecutar el upgrade de k3s | Renovate solo cambia `group_vars`; el procedimiento es la sección 2 |

### Activación

1. Commitea `renovate.json` y `.github/workflows/renovate.yml`.
2. Elige autenticación:
   - **`GITHUB_TOKEN`** (por defecto): activa en *Settings → Actions → General*
     la opción *Allow GitHub Actions to create and approve pull requests*.
   - **PAT** (recomendado si quieres que los PRs disparen CI): crea un
     fine-grained token con `Contents: read/write`, `Pull requests: read/write`
     e `Issues: read/write`, y guárdalo como secret `RENOVATE_TOKEN`. El
     workflow lo usa si existe.
3. *Actions → renovate → Run workflow*. Entre los PRs debería aparecer, por
   ejemplo, `cloudflare/cloudflared 2026.11.1 → 2026.12.x`; si no está, mira el
   issue *Dependency Dashboard*.

La cadencia la marca el cron del workflow, no un `schedule` de Renovate: así
`workflow_dispatch` funciona cualquier día. Si algún día instalas la GitHub App
en lugar del workflow, añade `"schedule": ["before 8am on monday"]` al
`renovate.json` para que no abra PRs a diario.

Los límites de PRs están holgados a propósito porque el cron es semanal:
`prHourlyLimit: 0` (sin tope por hora) y `prConcurrentLimit: 20`, para que una
tanda de actualizaciones no se quede en el *Dependency Dashboard* como
*rate-limited* mientras los auto-merges liberan hueco.

Con `GITHUB_TOKEN`, los PRs que abre Renovate **no disparan otros workflows**
(es una restricción de GitHub para evitar recursión): el lint de Ansible no
correría en el PR de `k3s_version`. Con PAT o con la GitHub App sí.

El workflow necesita `statuses: write`: con `minimumReleaseAge`, Renovate
escribe el status `renovate/stability-days` en sus ramas. Sin ese permiso la
API devuelve 403 y Renovate aborta con el mensaje engañoso
`Repository has changed during renovation` (el error real solo se ve con
`LOG_LEVEL=debug`).

### Avisos al revisar los PRs

1. **Arquitectura**: el cluster es `arm64`. Renovate no valida que el tag tenga
   manifiesto `linux/arm64`; uno sin esa plataforma acaba en
   `exec format error`. Los PRs de imagen van etiquetados `arm64`.
2. **Mayors**: Grafana 13 → 14 puede romper dashboards, AdGuard cambia la UI de
   puerto con facilidad (aquí escucha en el 80 del pod) y `sealed-secrets` debe
   subir a la par que `kubeseal`.
3. **k3s**: los tags son `v1.37.2+k3s1`. Renovate detecta los cambios de minor,
   pero las revisiones `+k3sN` del mismo minor pueden no ofrecerse porque el
   *build metadata* de semver no altera la precedencia. En ese caso, edita
   `k3s_version` a mano.
4. **Blast radius**: cada PR es una dependencia y fusionar = desplegar. El
   automerge cubre patch/minor/digest/pin tras 3 días de antigüedad; si algo
   rompe, se revierte el commit y Argo vuelve atrás en el siguiente ciclo.

### ¿Y el portfolio?

No: ya está automatizado de punta a punta y mejor que con Renovate. El flujo es
build en GitHub Actions → GHCR → `argocd-image-updater` detecta el tag en ~2 min
→ parchea la Application → rollout. Sin PRs, sin latencia y sin ruido.

Si Renovate también mirase `kubernetes/apps/portfolio/**`, abriría un PR por
cada build del sitio (varios al día) y competiría con el tag que Image Updater
escribe en el cluster. Por eso está en `ignorePaths`.

Solo tendría sentido pasarlo a Renovate si quisieras revisar cada despliegue
del portfolio antes de publicarlo. En ese caso habría que quitar el recurso
`ImageUpdater` (`kubernetes/apps/image-updater/portfolio-imageupdater.yaml`),
sacar el portfolio de `ignorePaths` y añadir un manager para `newTag` de
`kustomization.yaml`. No lo recomiendo: se pierde el despliegue automático y
cada build genera un PR.

### Dependabot

No está configurado y no aporta: solo cubriría `github-actions` (que Renovate ya
toca), no entiende manifiestos de Kubernetes ni `group_vars`, y no hay
`requirements.txt` ni Dockerfile. Si algún día se añade código con dependencias
npm/pip, se puede activar en paralelo sin conflicto.

## 5. Calendario recomendado

| Tarea | Frecuencia |
|---|---|
| Revisar `unattended-upgrades` y reiniciar si hay kernel nuevo | Mensual |
| Revisar avisos de Alertmanager (backup, nodos, disco) | Continuo |
| Revisar y fusionar PRs de Renovate | Semanal |
| Subir k3s un minor | Cuando salga release estable, con ventana |
| Actualizar Argo CD | Al fusionar el PR de Renovate, con ventana |
| Probar una restauración del backup | Tras cada cambio de versión de k3s |

## Ver también

- [`despliegue.md`](despliegue.md): Ansible vs Argo CD y política de sync.
- [`fase-7.md`](fase-7.md): backup, restauración y drill.
- [`ansible-guia.md`](ansible-guia.md): comandos seguros de Ansible.
