# AGENTS.md

Repo de infraestructura (no hay código de aplicación): Ansible para los nodos y,
más adelante, manifiestos en `kubernetes/`. README y docs están en español;
mantén ese idioma en prosa, docs y nombres de tareas Ansible.

## Comandos

Ejecuta siempre desde la raíz del repo: `ansible.cfg` usa rutas relativas
(`roles_path`, `inventory`, `collections_path`).

```bash
ansible all -m ping
ansible-playbook ansible/playbooks/bootstrap.yml -e ansible_user=admin --ask-pass --ask-become-pass --limit cluster0
ansible-playbook ansible/playbooks/phase0.yml --tags base,sd,sysctl,unattended
ansible-playbook ansible/playbooks/phase0.yml --tags ssh,firewall,fail2ban
ansible-playbook ansible/playbooks/phase0.yml --tags pi
ansible-playbook ansible/playbooks/phase1.yml
ansible-playbook ansible/playbooks/phase7.yml
ansible-playbook ansible/playbooks/verify.yml
```

- Ansible está instalado en el sistema (`/usr/bin/ansible`). Si existe
  `.venv/`, los mismos comandos funcionan con `.venv/bin/...`.
- **`make` no está instalado en el WSL del usuario**: el `Makefile` existe, pero
  usa los comandos `.venv/bin/...` directamente.
- Las colecciones viven en `ansible/collections` (ignorado por git). Si falta
  `community.general` (módulo `ufw`):
  `.venv/bin/ansible-galaxy collection install community.general -p ansible/collections`
- `stdout_callback = yaml` no existe en ansible-core 2.22; ya está configurado
  como `default` + `result_format = yaml`. No lo cambies.
- `sudo` en WSL pide contraseña; para tareas root no interactivas usa
  `wsl.exe -u root -e sh -c '...'`.

## Orden de la Fase 0

`base,sd,sysctl,unattended` → `ssh,firewall,fail2ban` → `pi` → **reiniciar** →
`verify`. El reinicio es obligatorio: aplica EEPROM/config.txt, watchdog y
journald en RAM. No ejecutes `firewall`/`ssh` a la vez que `base` sin motivo.

## Inventario y acceso

- Automatización siempre como `ansible` (NOPASSWD sudo). `admin` es solo
  interactivo y **no** tiene sudo sin contraseña.
- Jerarquía: `k3s_cluster` → `k3s_server` (los tres nodos, etcd embebido) y
  `k3s_primary` (cluster0: inicializa el datastore y ejecuta el backup).
  `k3s_agents` queda solo para nodos que se añadan como agentes.
- El backup (Fase 7) se ejecuta una sola vez, desde `k3s_primary`, no en cada
  server.
- Un nodo recién flasheado necesita `bootstrap.yml` como `admin` antes de
  Ansible; crea `ansible` con la clave del portátil y sudo NOPASSWD.
- `cluster2` (2 GB) lleva la etiqueta `homelab.io/role=light` y **ya no tiene
  taint** (retirado el 2026-12-02 para repartir carga): el observatorio y el
  portfolio se reparten entre los tres nodos, y Radar prefiere ese nodo con
  `nodeAffinity` blanda. Las etiquetas/taints se declaran en `hosts.yml`
  (`k3s_node_labels` / `k3s_node_taints`) y las aplica el rol `k3s`; si se
  vuelve a poner un taint, hay que declararlo también allí o el playbook lo
  reaplicará.
- La versión de k3s fijada está en
  `ansible/inventory/production/group_vars/all.yml` (`v1.37.2+k3s1`). El README
  puede estar desfasado; manda `group_vars`.

## Gotchas verificados (no los "arregles")

- `sshd` aplica la **primera** directiva: el drop-in propio debe ser
  `/etc/ssh/sshd_config.d/00-homelab.conf`; con `99-...` pierde frente a
  `50-cloud-init.conf` (`PasswordAuthentication yes`).
- `/boot/firmware` es FAT: `backup: true` en Ansible falla por nombres con `@`
  y `~`. Se usa una copia `config.txt.orig`.
- `rpi-eeprom-update` sale con 1 si hay actualización; hay que ejecutar
  `rpi-eeprom-update -a` y reiniciar.
- cgroups: comprueba `cat /sys/fs/cgroup/cgroup.controllers` (debe incluir
  `memory`), no `/proc/cgroups`. El fix vive en `cmdline.txt`.
- Swap/zram debe seguir desactivado (`Mechanism=none` en `rpi-swap`); kubelet
  no arranca con swap.
- journald es **persistente** en los nodos con raíz en SSD (500 MB,
  `homelab_root_on_ssd: true`). En un nodo con raíz en SD el rol `common` lo
  deja en RAM y los logs no sobreviven al reinicio.
- `.local` depende de avahi. Si el proceso aparece como `cluster0-N.local`, hay
  conflicto de nombre: revisa `/etc/avahi/hosts` en todos los nodos por
  entradas estáticas que reclamen la misma IP.
- UFW permite puertos del cluster solo desde `192.168.1.0/24`; un cambio de
  puerto en k3s exige actualizar `ansible/roles/common/tasks/main.yml`. Incluye
  **2379/2380 (etcd)**: sin ellos los servers nuevos no se unen y k3s repite
  `MemberAdd request timed out`.
- Argo CD se **autogestiona** (`kubernetes/apps/argocd`, Application `argocd`):
  la base es remota (`install.yaml` del tag) y `server.insecure` vive en
  `cmd-params.yaml`, no en un `kubectl patch`. Es la única app con
  `prune: false` y con `ignoreDifferences` en `/data` de `argocd-secret`. Si
  queda inservible, `scripts/bootstrap-argocd.sh` (idempotente) reinstala y
  adopta. Los CRDs grandes siguen necesitando server-side apply.
- AdGuard Home escucha la UI en el puerto **80** del pod (se eligió en el
  asistente). Probes, `containerPort` y Service deben apuntar a 80; si apuntan
  a 3000 el pod nunca queda `Ready` y el DNS se queda sin endpoints.
- AdGuard corre como **StatefulSet de 3 réplicas** (una por nodo, PVC `conf` y
  `work` por pod, sembrados desde el SealedSecret `adguard-config`). La Service
  `adguard-dns` lleva `externalIPs: [192.168.1.100]` (VIP de keepalived) con
  `externalTrafficPolicy: Local`: el nodo que tiene la VIP siempre tiene un
  AdGuard local. `adguardhome-sync` replica la config de `adguard-1` (origen) a
  0/2 cada 10 min, y la UI (`adguard-web`, Ingress) apunta a `adguard-1` para
  que los cambios se repliquen; las estadísticas son por instancia. La
  contraseña de admin vive como hash bcrypt en el SealedSecret
  `adguard-config`; si se cambia desde la UI hay que re-sellarlo
  (`docs/runbooks.md`).
- El rol `pi` ya aplica el fix de cgroups y desactiva swap/zram (antes se
  hacía a mano). Sigue siendo obligatorio reiniciar tras la Fase 0.
- Windows prefiere los DNS IPv6 que anuncia el router. Ya no debería hacer
  falta (el router entrega AdGuard en IPv4 e IPv6 y la NRPT se retiró el
  2026-11-21), pero si `home.arpa` deja de resolver en el portátil mientras
  `nslookup x.homelab.home.arpa 192.168.1.100` responde, revisa los DNS del
  DHCP: como último recurso, una regla NRPT
  (`Add-DnsClientNrptRule -Namespace '.homelab.home.arpa' -NameServers
  192.168.1.100`). WSL2 hereda el resolver de Windows.
- Observabilidad (`namespace observability`): `node-exporter` no tiene
  `/-/healthy` (probes a `/` y TCP); la salud de `kube-state-metrics` está en
  `:8080/healthz`, no en telemetría; Grafana usa rootfs de solo lectura con
  `GF_PLUGINS_PREINSTALL_DISABLED=true`. Prometheus scrapea la IP del nodo, así
  que UFW abre `9100` y `10250` desde `cluster_cidr`/`service_cidr`.
  Alertmanager es un **StatefulSet de 2 réplicas** con `emptyDir`, gossip en
  `9094` (`alertmanager-headless`) y anti-affinity por nodo; Prometheus apunta a
  los dos pods y Alertmanager deduplica las notificaciones. Usa un receiver
  `ntfy` (topic en `SealedSecret`) y **todos** los valores del `payload` van con
  `toJson`: Alertmanager reinterpreta como YAML el texto renderizado y un
  `summary: detalle` convertía `message` en un objeto que ntfy rechazaba como
  JSON inválido;
  el backup escribe `k3s_backup_last_success_timestamp_seconds` en
  `/var/lib/node-exporter/textfile` y node-exporter lo expone con el textfile
  collector. Prometheus no recarga solo: reinicia el pod o haz POST a
  `/-/reload` tras tocar reglas o config.
- k3s no separa el plano de control: el proceso `k3s` sirve `apiserver_*` y
  `scheduler_*` en el `/metrics` del kubelet (`10250`), así que el
  job `kubelet` ya los trae. Traefik también sirve `/metrics` en el puerto
  `9100` del pod por defecto en el chart de k3s. No añadas un scrape a `6443`
  ni un `HelmChartConfig` para esto.
- Homepage con `readOnlyRootFilesystem: true` necesita montar **todos** los
  ficheros de `/app/src/skeleton` (`settings`, `services`, `widgets`,
  `bookmarks`, `kubernetes`, `docker`, `proxmox`, `custom.css`, `custom.js`);
  si falta uno, el contenedor muere con `EROFS: read-only file system`. También
  valida la cabecera `Host` (`HOMEPAGE_ALLOWED_HOSTS`): incluye el host del
  Ingress **y** `$(MY_POD_IP):3000` para las probes. Los montajes `subPath` no
  se refrescan en caliente: al tocar `config.yaml` actualiza la anotación
  `homelab.io/config-hash` del Deployment (`sha256sum` del fichero). Un `: `
  sin comillas dentro de un `description` rompe `services.yaml` ("bad
  indentation of a mapping entry"): entrecomilla el valor.
- Radar (`kubernetes/apps/radar`, `radar.homelab.home.arpa` y
  `radar.dbarroso.dev` tras Cloudflare Access): RBAC de **solo lectura** (el
  del chart oficial + `pods/log`, `metrics.k8s.io` y los grupos de Argo CD,
  helm-controller, system-upgrade-controller, Traefik y Sealed Secrets). Sin
  auth en la LAN, así que corre con `--disable-exec` y `--mcp-read-only`; el
  endpoint bueno para agentes es `/mcp-readonly`, nunca `/mcp`. Valida la
  cabecera `Host` (`--allowed-hosts`): deben estar el host del Ingress, el del
  Service, el FQDN y el que usan las probes (`httpHeaders: Host: radar.radar`,
  porque el kubelet manda la IP del pod). El timeline vive en memoria y se
  pierde al reiniciar; una sola réplica a propósito. Ver `docs/radar.md`.
- Cloudflare Tunnel (`namespace cloudflared`): el token va en el Secret
  `cloudflared-token` (clave `token`; la *variable* sí se llama
  `TUNNEL_TOKEN`), **nunca** en los `args` del
  Deployment: esos están en Git y el token acabaría commiteado. La probe buena
  es `/ready` en `:2000` — proceso vivo no implica túnel registrado, y un TCP
  check deja pasar pods "sanos" con el sitio caído. El token no se refresca en
  caliente: tras cambiarlo, `rollout restart`. Todas las public hostnames
  apuntan a `http://traefik.kube-system.svc.cluster.local:80`, así que el
  enrutado sigue viviendo en los `Ingress`. El dashboard **no** acepta
  wildcards en public hostnames.
- Sealed Secrets (`namespace sealed-secrets`): el controller **no adopta** un
  `Secret` creado a mano; hay que borrarlo y esperar a que lo recree
  (`already exists and is not managed by SealedSecret`). La clave privada vive
  en el Secret `sealed-secrets-key*` y no está en Git: sin backup, todos los
  `SealedSecret` quedan indescifrables. `kubeseal` debe ir con la misma versión
  que el controller (`v0.41.2`). El cifrado está atado a namespace + nombre.
  `repo-homelab` sigue siendo bootstrap manual porque Argo lo necesita para
  leer el repo; lo crea `scripts/bootstrap-argocd.sh`, igual que
  `homelab-root`.
- Image Updater (`kubernetes/apps/image-updater`, namespace `argocd`): usa
  `writeBackConfig.method: argocd`, así que **no** necesita credenciales de
  Git ni rotar claves. Parchea `spec.source.kustomize.images` de la Application
  `portfolio`; el app-of-apps debe ignorar ese campo (`ignoreDifferences`) o su
  `selfHeal` lo revierte. El tag no queda en Git: en un cluster nuevo se usa el
  del repo y el siguiente ciclo (~2 min) lo corrige. Estrategia `newest-build`
  porque los tags son `sha-<commit>` y no se ordenan por nombre; con
  `platforms: [linux/arm64]` para elegir el manifiesto correcto.
- Backup: con **etcd embebido** (desde el 2026-12-12) el rol `backup` hace
  `k3s etcd-snapshot save`, lo empaqueta con el token y `/etc/rancher/k3s` +
  `server/{tls,cred,manifests}`, y lo sube a R2 con rclone (Secret
  `kube-system/r2-backup`). El timer `k3s-backup.timer` (03:15) corre solo en
  `k3s_primary`. Restauración: `k3s-datastore-restore <tar.gz> --yes
  [--new-host]`, que ejecuta `k3s server --cluster-reset
  --cluster-reset-restore-path`; en HA hay que resetear el resto de servers
  para que se reúnan. El backup SQLite de la Fase 7 ya no aplica
  (`docs/fase-7.md` queda como histórico). `rclone` 1.60.1 de Trixie necesita
  `--s3-no-head` con R2.
- Almacenamiento USB/SSD: los adaptadores **JMicron (`152d:0583`) no sirven**
  en el Pi 4: las lecturas grandes cuelgan el VL805 (`Host System Error`,
  `uas_eh_abort`) y el arranque USB falla. El **UGREEN con Realtek
  (`0bda:9201`)** funciona (UAS, ~324 MB/s, SMART y arranque USB); ASMedia
  (`174c:…`) es la otra opción segura. `smartctl` **siempre** con `-d sat`:
  sin ese flag el controlador xHCI muere. Si se cae, se recupera sin reiniciar:
  `echo 0000:01:00.0 > /sys/bus/pci/drivers/xhci_hcd/unbind` y luego `bind`.
  **Un clon rsync de la SD no arranca por USB** (el kernel no monta la raíz);
  una **instalación limpia con la imagen oficial sí** (ver `docs/ssd-ha.md`).
  Con el SSD arrancando, `BOOT_ORDER=0xf14`; mientras no arranque, `0xf41`.
  Los tres SSD son **Kingston SV300** (SandForce, 120 GB, usados; vida 95/95/86 %).
  Con PoE el firmware no detecta fuente de 3 A: `usb_max_current_enable=1` en
  `config.txt` sube el límite USB (no había bajo voltaje: `throttled=0x0`).
  El initramfs va con `MODULES=dep` y sin módulos USB, pero en este kernel
  `uas`, `usb-storage`, `sd_mod` y `xhci` son `=y`.
- PVC `local-path`: no están en el snapshot de etcd. El rol `pvc_backup`
  (Fase 7b, en todos los nodos) hace un **tar semanal** de
  `/var/lib/rancher/k3s/storage` (domingo 04:00) y lo sube a R2 en
  `<folder>/pvc/<host>/` (21 días). Acepta `tar` rc=1 porque Prometheus escribe
  el WAL durante la copia. Tamaños: ~12 MB en cluster0 (AdGuard+Grafana) y
  ~700 MB en cluster1 (Prometheus).
- `rpi-eeprom-config` y `BOOT_ORDER`: el firmware **solo escribe la EEPROM si
  cambia la versión del bootloader**; una actualización de solo-config con la
  misma versión se consume (`recovery.bin` desaparece) y se ignora. Además su
  salida va **rellena de bytes NUL** hasta un tamaño fijo: un `echo >>` deja el
  `BOOT_ORDER` detrás de los NUL y no se aplica. Para forzar: filtrar con
  `rpi-eeprom-config | tr -d '\000' | sed '/^$/d'`, añadir `BOOT_ORDER`, construir
  la imagen con `rpi-eeprom-config --config conf --out img -t <epoch>` y aplicar
  con `RPI_EEPROM_ALLOW_DOWNGRADE=1 rpi-eeprom-update -d -f img` (permite bajar
  la versión con timestamp nuevo). Pasó en cluster2.
- Reinstalar un server deja su **miembro huérfano en etcd**: el nodo nuevo falla
  con `duplicate node name found`. Quitarlo con `etcd-client`
  (`apt install etcd-client`) y los certs de
  `/var/lib/rancher/k3s/server/tls/etcd/` (`--cacert server-ca.crt --cert
  client.crt --key client.key`, endpoint `https://127.0.0.1:2379`). Si el
  `/var/lib/rancher/k3s/server/db/etcd` local del nodo quedó corrupto tras
  reinicios a mitad de join (panic de raft), en un nodo secundario borrarlo y
  dejar que reentre. **En el primario (tiene `cluster-init: true`) borrarlo a
  secas hace que k3s cree un clúster nuevo y aislado**: hay que parar k3s,
  quitar el miembro viejo del principal con `etcdctl member remove` desde otro
  server, cambiar `/etc/rancher/k3s/config.yaml` del primario a `server:` +
  `token-file:` (con el token de un server sano) y arrancarlo para que se una
  como miembro nuevo. Un apagado en caliente del primario puede dejar su WAL de
  etcd corrupto con `tocommit(...) is out of range [lastIndex(...)]`.
- Los PoE HAT (Waveshare PoE HAT (B)) **no llevan ventilador**; no hay control
  por I²C ni jumper de ventilador que configurar.

- Observatorio (`kubernetes/apps/observatory`): el Ingress usa PathPrefix
  `/live` sobre el host del portfolio; si se cambia el prefijo hay que
  actualizar `server.js`, `index.html` y los assets. Los ficheros web viven en
  un `configMapGenerator`; Kustomize reescribe el nombre con hash en el
  Deployment, así que un cambio de assets provoca rollout solo. El contenedor
  corre como **65534** para leer el token de la ServiceAccount (modo 0640).
  Nunca exponer Secrets, logs, IPs internas ni PromQL libre: el BFF solo tiene
  consultas cerradas y el RBAC es de solo lectura. Corre con **3 réplicas** (una
  por nodo, `topologySpreadConstraints` + PDB `minAvailable: 2`) y es
  stateless: las cachés se recalculan desde Prometheus. El probe público sale a
  `https://dbarroso.dev/live/healthz` (hairpin por Cloudflare), por eso la
  latencia parece alta desde dentro.

## Estado y convenciones

- Fases 0, 1 y 2 completadas: k3s `v1.37.2+k3s1` (flannel, Traefik, ServiceLB,
  local-path) y Argo CD `v3.6.1` gestionando las apps de `kubernetes/`; desde
  el 2026-11-25 Argo CD también se gestiona a sí mismo
  (`kubernetes/apps/argocd`).
- Fase 3 completada: AdGuard Home `v0.107.80` en `kubernetes/apps/adguard`
  (namespace `adguard`), DNS en la VIP `192.168.1.100:53` (keepalived + externalIPs, 3 réplicas) y UI en
  `adguard.homelab.home.arpa`. La UI escucha en el puerto **80** del pod. El
  router entrega `192.168.1.100` como DNS IPv4 y la regla NRPT de
  Windows ya se ha retirado.
- Fase 4 parcial (secretos): Sealed Secrets `v0.41.2` en `kubernetes/apps/sealed-secrets`
  (namespace `sealed-secrets`, app de Argo incluida). El token de `cloudflared`
  es un `SealedSecret` y el controller recrea el `Secret`; la clave privada está
  respaldada en `~/.config/homelab/sealed-secrets-key.yaml` (fuera del repo).
  Falta el TLS interno con CA propia. Ver `docs/fase-4.md`.
- Fase 5 parcial: Prometheus + Grafana + `node-exporter` +
  `kube-state-metrics` + Alertmanager en `kubernetes/apps/observability`
  (namespace `observability`); dashboards `Homelab - Cluster`,
  `Homelab - Workloads`, `Homelab - Pods`, `Homelab - Control plane` y
  `Homelab - Ingress (Traefik)` en `grafana.homelab.home.arpa` (contraseña de
  admin cambiada a mano y no versionada; acceso anónimo de solo lectura). Cada
  dashboard es **una clave** del ConfigMap `grafana-dashboard-homelab`: el
  proveedor `file` lee el directorio montado y no hace falta reiniciar Grafana.
  El job `kubelet` ya trae `apiserver_*` y `scheduler_*`; el job
  `traefik` scrapea el puerto 9100 de Traefik. Alertmanager
  (`alertmanager.homelab.home.arpa`, StatefulSet de 2 réplicas con gossip)
  evalúa 7 reglas y notifica a **ntfy.sh** con el receiver `ntfy`: el topic es
  un `SealedSecret` (`ntfy-topic`) montado como plantilla, porque no puede ir en
  Git. Publica contra la raíz con un `payload` JSON propio (en `/<topic>`, ntfy
  trata el cuerpo como texto plano) y los valores del payload van con `toJson`.
  No recarga solo: tras tocar la config, `rollout restart sts/alertmanager` o
  `kill -HUP 1`. Ver `docs/fase-5.md`.
- Panel de inicio: Homepage `v2.8.0` en `kubernetes/apps/homepage` (namespace
  `homepage`), en `homepage.homelab.home.arpa`; enlaza Argo CD, Grafana,
  Prometheus, AdGuard, el portfolio, el observatorio y Radar.
- Radar: `kubernetes/apps/radar` (namespace `radar`), en
  `radar.homelab.home.arpa` y `radar.dbarroso.dev` (detrás de Cloudflare
  Access). UI de Kubernetes de solo lectura con issues, topología, timeline,
  Helm, Argo CD y auditoría, más un servidor MCP en `/mcp-readonly`. Ver
  `docs/radar.md`.
- Fase 6 desplegada: Cloudflare Tunnel (`kubernetes/apps/cloudflared`, 2
  réplicas) conectado al borde con el dominio `dbarroso.dev`. Public hostnames
  activos: raíz (portfolio), `lab` (Homepage), y `grafana`, `argocd` y `radar`
  (estos tres detrás de Cloudflare Access). **Prometheus no se publica**
  (decisión): no tiene regla pública en el `Ingress` ni public hostname, y su
  UI no tiene autenticación.
  Sin cert-manager: el TLS público lo termina Cloudflare. Ver `docs/fase-6.md`.
- Fase 7 (histórica): backup SQLite diario en `/var/backups/k3s` (4 copias) y
  réplica en R2 (`homelab/k3s`, 14 días) con credenciales en el SealedSecret
  `kube-system/r2-backup`. Restauración probada el 2026-11-22 (18 s de caída)
  con `k3s-datastore-restore` y modo `--new-host`. Sustituida por los snapshots
  de etcd (ver arriba); los PVC de AdGuard nunca entraron en el datastore.
- Almacenamiento en SSD y HA: **los tres nodos arrancan del SSD desde el
  2026-12-12** (instalación limpia con imagen oficial; cluster0 con un clon
  `rpi-clone` posterior), `homelab_root_on_ssd: true` en los tres y journald
  persistente. **HA aplicada**: los tres son `control-plane,etcd` con etcd
  embebido; cluster0 migró el SQLite con `cluster-init` y cluster1/2 se
  reinstalaron como servers. Backup con snapshots de etcd. Las SD siguen
  puestas como reserva de arranque (`BOOT_ORDER=0xf14`). Ver `docs/ssd-ha.md`.
- Observatorio público: `kubernetes/apps/observatory` sirve
  `dbarroso.dev/live` (Ingress PathPrefix `/live`, gana a `/` del portfolio) y
  `observatory.homelab.home.arpa`. BFF Node sin dependencias; consulta
  Prometheus, la API de Kubernetes y Alertmanager con una ServiceAccount de solo
  lectura. UI terminal con explicaciones en dos niveles, topología clicable,
  recorrido guiado, fichas de workloads y dashboards nativos (sin PromQL desde
  el navegador). Enlaces `?lang`, `?tab`, `?range`, `?node` y `?workload`; sin
  modo reclutador. Ver `docs/observatorio.md`.
- Automatización: la Application raíz `homelab-root` (app-of-apps) gestiona
  `kubernetes/argocd/`, así que añadir una app es solo commitear su
  `*-app.yaml`. `.github/workflows/ansible.yml` linta Ansible. El tag del
  portfolio lo actualiza `argocd-image-updater` en el cluster. El resto de
  imágenes y `k3s_version` los vigila Renovate (`renovate.json` +
  `.github/workflows/renovate.yml`, lunes 04:00 UTC): auto-mergea imágenes de
  apps en `patch`/`minor`/`digest`/`pin` tras 3 días de antigüedad; `major`,
  k3s, Argo CD y Sealed Secrets siguen siendo merge manual. El portfolio y
  `image-updater/` están excluidos a propósito. Ver `docs/actualizaciones.md`.
- Portfolio: `kubernetes/apps/portfolio` (namespace `portfolio`, 3 réplicas de
  `nginx-unprivileged`). La imagen la construye el repo del sitio
  (`dbarrosourr/dbarrosourr.github.io`) en GitHub Actions y se publica en
  `ghcr.io/dbarrosourr/cv-portfolio:sha-<commit>`; `argocd-image-updater`
  (Application `image-updater`, namespace `argocd`) actualiza el tag cada ~2
  min. El paquete de GHCR debe ser **público** o el kubelet no puede
  hacer pull. `dbarrosourr` es una **organización**, así que GitHub bloquea el
  cambio a público hasta que la org lo permite en *Settings → Packages →
  Package Creation → Public*; el síntoma es `ErrImagePull` con
  `unknown status ... 401 Unauthorized` en el token anónimo, y el backoff del
  kubelet dura hasta 5 min (borrar los pods fuerza el reintento).
- Kubeconfig local en `~/.kube/homelab.yaml`; `kubectl` en `~/.local/bin`. El
  API se publica en la **VIP `192.168.1.99`**, el DNS del hogar en la **VIP
  `192.168.1.100`** y el Ingress en la **VIP `192.168.1.97`** (las tres con
  keepalived/VRRP, rol `vip`). cluster0 vive en `192.168.1.90`; `.100` es VIP,
  no la IP de un nodo. Si el API falla en el nodo que tiene las VIPs, el
  health-check las mueve en ~6 s. cluster0 es MASTER (prioridad 150). La `.97`
  se declara en `kubernetes/apps/traefik` (`HelmChartConfig`); no parchees el
  Service a mano: un upgrade de Traefik borraría el parche.
- Argo CD lee el repo con la deploy key del Secret `repo-homelab` (namespace
  `argocd`); la clave privada no está en Git.
- Remoto `origin` por SSH: `git@github.com:byMagg/homelab-infrastructure.git`.
- Nunca commitees kubeconfig, claves ni secretos (ver `.gitignore`).
- No edites archivos gestionados por Ansible directamente en los nodos:
  cambia rol/plantilla y vuelve a aplicar el playbook.
