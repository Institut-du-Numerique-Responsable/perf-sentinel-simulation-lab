<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/Institut-du-Numerique-Responsable/.github/main/profile/assets/inr-logo-horizontal-blanc.svg">
    <img src="https://raw.githubusercontent.com/Institut-du-Numerique-Responsable/.github/main/profile/assets/inr-logo-horizontal-couleur.svg" alt="Institut du Numérique Responsable" width="300">
  </picture>
</p>

🇬🇧 [English version](README.md)

🌐 **Pour découvrir Perf Sentinel, nous recommandons le site plutôt que ce README :** [perf-sentinel.dev](https://perf-sentinel.dev/fr/), avec une démo en direct, un [guide](https://perf-sentinel.dev/fr/guide), un [synoptique animé](https://perf-sentinel.dev/synoptique/?lang=fr) et la [documentation](https://perf-sentinel.dev/docs/fr/).

# Laboratoire de simulation Perf Sentinel

Cluster Kubernetes local préconfiguré pour valider perf-sentinel
face à des services instrumentés dans de nombreuses stacks. Le lab
fournit une stack d'observabilité, dix-huit services qui présentent
volontairement des anti-patterns de performance (trois services cœur Java 25 + Spring Boot 4
et quinze services multistack), et un pipeline de validation piloté
par k6 qui vérifie que perf-sentinel classe correctement chaque pattern.
Il sert aussi de palier de validation avant tag pour perf-sentinel. Chaque
version validée est consignée dans le registre `release-gate/lab-validations.txt`
du dépôt perf-sentinel.

## À quoi il sert

Le projet est un consommateur externe de perf-sentinel. Il déploie un
cluster k3d local (CNI Cilium, NetworkPolicy zero-trust) avec
OpenTelemetry Collector, Tempo, Prometheus, Grafana, le daemon
perf-sentinel, PostgreSQL, ainsi que les trois services cœur Java du namespace
`shop` (`order-service`, `payment-service`, `notification-service`),
qui produisent à la demande les douze classes canoniques d'anti-patterns via
les endpoints `/api/fault/*`. Une extension multistack ajoute quinze
services qui reproduisent les mêmes anti-patterns sur la JVM
(Quarkus, Quarkus + Mutiny, Helidon MP, Helidon SE, Kotlin + Ktor), .NET, Go, NestJS,
Django, FastAPI, PHP (Laravel, Symfony), Ruby on Rails et Rust
(Diesel, SeaORM). Voir
[docs/MULTISTACK.md](https://github.com/Institut-du-Numerique-Responsable/perf-sentinel-simulation-lab/blob/main/docs/MULTISTACK.md).

`make seed-services && make validate-findings` exécute les douze scénarios
k6 sur les services cœur Java et indique combien d'anti-patterns
perf-sentinel a détectés sur le service attendu. `make verify-all-scenarios`
exécute la suite complète des scénarios de déploiement, de CI, de résilience, d'énergie
mesurée et de divulgation, documentée dans
[docs/SCENARIOS.md](https://github.com/Institut-du-Numerique-Responsable/perf-sentinel-simulation-lab/blob/main/docs/SCENARIOS.md).

## Prérequis

- macOS (Apple Silicon ou Intel) ou Linux x86_64.
- Docker Desktop ≥ 4.30 ou Colima ≥ 0.7. Allouez au moins 8 GiB de
  RAM à Docker.
- `brew install k3d kubectl helm` (versions minimales : k3d 5.x, kubectl
  1.30+, helm 3.14+ ou 4.x).
- `python3` (préinstallé sur les versions récentes de macOS) pour la mise en forme du JSON dans
  `make status`. `batch-otlp-file` a aussi besoin du module `msgpack`
  (`python3 -m pip install --user msgpack`) pour parler le format réseau
  dd-trace v0.4 ; sans lui, il échoue franchement, là où `datadog-bridge`
  se contente de sauter sa partie en direct.
- Un accès réseau au premier `make up` (charts Helm et image GHCR de
  perf-sentinel).

## Démarrage rapide

```bash
git clone <this-repo> perf-sentinel-simulation-lab
cd perf-sentinel-simulation-lab
make up
open http://localhost:3000   # Grafana, admin / admin
```

`make up` installe Cilium puis amorce la stack, soit environ 8 à
10 minutes à la première exécution. Les suivantes sont plus rapides grâce aux
caches Docker et Helm. Après un `k3d cluster start` sur un cluster
existant, lancez `make recover` pour redémarrer Cilium et les pods qui ne sont pas Ready.

## Architecture

Vue d'ensemble :

```
  Services app (shop) ─┐
                       │ OTLP gRPC/HTTP
                       ▼
                  OTel Collector (DaemonSet)
                  ├─ otlphttp ──> Tempo  (stockage des traces)
                  ├─ otlphttp ──> daemon perf-sentinel  (findings)
                  └─ prometheus :8889/metrics
                                  ▲
   Prometheus  ──── scrape ServiceMonitor ─── perf-sentinel /metrics
       │
       └──> Sources de données Grafana : Prometheus + Tempo
```

Détails complets et justifications : [docs/ARCHITECTURE.md](https://github.com/Institut-du-Numerique-Responsable/perf-sentinel-simulation-lab/blob/main/docs/ARCHITECTURE.md).

## Ce que vous obtenez

| Service                       | URL                                | Identifiants                                 |
|-------------------------------|------------------------------------|----------------------------------------------|
| Grafana                       | http://localhost:3000              | admin / admin                                |
| API du daemon perf-sentinel   | http://localhost:14318             | aucun (lab local)                            |
| Postgres (interne au cluster) | postgres.db.svc.cluster.local:5432 | utilisateur `lab`, voir `.postgres-password` |

Les endpoints exposés sur l'hôte reposent sur des `kubectl port-forward` lancés en
arrière-plan par `make up`. Arrêtez-les avec `./scripts/port-forward.sh stop`
ou `make down`.

Namespaces :

- `observability` : Tempo, Prometheus, Grafana, OTel Collector, le
  daemon perf-sentinel, et les mocks d'énergie Scaphandre, Kepler et
  Redfish.
- `db` : PostgreSQL 18.3 avec les schémas cœur `orders`, `payments`,
  `notifications`, plus un schéma par service multistack.
- `shop` : les services applicatifs (les 3 services cœur Java, et les
  services multistack une fois déployés).
- `ci` : réservé aux expériences de CI dans le cluster.
- `gitlab-ce` : GitLab CE, déployé à la demande par `make up-gitlab` pour
  valider le template GitLab CI de perf-sentinel.

## Cibles make

```bash
make up           # amorçage complet (installe Cilium, puis la stack)
make down         # détruit le cluster
make reset        # down puis up
make recover      # redémarre Cilium + les pods non Ready après un démarrage du cluster
make validate     # validation hors ligne (manifestes, helm, dashboards, scripts)
make status       # état des pods et santé des endpoints du daemon (curl)
make logs         # suit les logs du namespace observability
make grafana      # ouvre Grafana dans le navigateur
make psql         # ouvre un shell psql sur la base de données du lab
make inspect      # lance le TUI perf-sentinel (binaire requis sur l'hôte)
make help         # liste toutes les cibles

# Déploiement des services (nécessite d'abord `make up`)
make seed-services                         # les 3 services cœur Java
make seed-quarkus-svc ... seed-symfony-svc # les 15 services multistack (voir make help)
make validate-findings                     # 12 scénarios k6 sur les services cœur, vérifie les findings

# Suite de scénarios
make verify-all-scenarios   # exécute tous les scénarios (voir docs/SCENARIOS.md et make help)
make verify-disclose        # divulgation périodique, gaspillage à deux niveaux (schéma v1.1)
# plus une cible verify-<name> par scénario, listée par make help

# GreenOps et énergie mesurée (optionnel)
make seed-electricity-maps / verify-electricity-maps
make seed-scaphandre-mock / seed-kepler-mock / seed-redfish-mock / seed-kepler-exporter
make verify-measured-energy-chain

# CNI et politique réseau
make up-cni / install-cni / reset-cni
make apply-network-policies / remove-network-policies / verify-network-policies
make hubble-ui              # ouvre l'interface des flux Cilium Hubble

# Utilitaires
make smoke / ps / redeploy-services / teardown-services / clean-images
make capture-greenops-screenshot

# Tests de limites (charge synthétique à sémantique I/O, voir docs/SCENARIOS.md)
make seed-tracegen          # construit + importe l'image du générateur de charge
make seed-daemon-local      # image du daemon depuis un checkout local (pré-release)
make verify-limit-batch-volume / verify-limit-trace-shapes
make verify-limit-service-cardinality / verify-limit-saturation-curve
make verify-limit-multi-source / verify-limit-prod-window-soak

# Validation du template GitLab CI (optionnel, ~10 min)
make up-gitlab / seed-gitlab-project / verify-gitlab-perf-sentinel / down-gitlab
```

## Vérifications après `make up`

```bash
# 1. Tous les pods Ready
kubectl get pods -A

# 2. Grafana joignable
open http://localhost:3000

# 3. Le daemon perf-sentinel répond
curl -s http://localhost:14318/api/status | python3 -m json.tool

# 4. Pas encore de findings (aucun tant que du trafic n'est pas injecté)
curl -s http://localhost:14318/api/findings | python3 -m json.tool

# 5. Tempo prêt
curl -s http://localhost:3200/ready

# 6. Postgres joignable depuis le cluster
make psql
\dn

# 7. Le daemon expose des métriques Prometheus
curl -s http://localhost:14318/metrics | grep '^perf_sentinel_'
```

## Configuration de perf-sentinel

Le daemon se configure via la ConfigMap `perf-sentinel-daemon-config`
(montée sur `/etc/perf-sentinel/config.toml`). Valeurs par défaut du lab
utiles à l'exploitation :

```toml
[daemon]
listen_address = "0.0.0.0"
listen_port_http = 14318
listen_port_grpc = 14317
max_active_traces = 10000
trace_ttl_ms = 30000              # aligné sur la production, voir le commentaire du manifeste
api_enabled = true
environment = "staging"

[daemon.correlation]
enabled = true
window_minutes = 5

[detection]
n_plus_one_min_occurrences = 5
sanitizer_aware_classification = "strict"

[green.electricity_maps]           # opt-in, voir docs/GREENOPS.md
endpoint = "https://api.electricitymaps.com/v4"
emission_factor_type = "direct"
temporal_granularity = "5_minutes"

[green.electricity_maps.region_map]
"eu-west-3" = "FR"
```

La ConfigMap complète, avec ses commentaires en ligne, se trouve dans
[`manifests/perf-sentinel-daemon.yaml`](https://github.com/Institut-du-Numerique-Responsable/perf-sentinel-simulation-lab/blob/main/manifests/perf-sentinel-daemon.yaml).
Les ports 14317/14318 (au lieu des valeurs par défaut 4317/4318) évitent la confusion
avec les ports OTLP standard utilisés par Tempo et l'OTel Collector.

Pour changer ces valeurs, modifiez `manifests/perf-sentinel-daemon.yaml`,
réappliquez avec `kubectl apply -f`, puis
`kubectl rollout restart deployment/perf-sentinel-daemon -n observability`.

## Services cœur et anti-patterns

Trois services Spring Boot 4 résident dans le namespace `shop`. Chacun
expose un endpoint `/api/fault/<pattern>` par anti-pattern dont il a la charge,
ainsi que les endpoints actuator health et prometheus.

| Service              | Port | Schéma Postgres | Fautes exposées                                                     |
|----------------------|------|-----------------|---------------------------------------------------------------------|
| order-service        | 8080 | orders          | n_plus_one_sql, redundant_http, slow_sql, pool_saturation, n_plus_one_messaging, slow_messaging |
| payment-service      | 8081 | payments        | redundant_sql, slow_http                                            |
| notification-service | 8082 | notifications   | n_plus_one_http, excessive_fanout, chatty_service, serialized_calls |

Ensemble, ils couvrent les douze classes de détection canoniques.
`make validate-findings` les exerce toutes les douze au moyen de Jobs k6 exécutés
dans le cluster et vérifie que chaque scénario produit au moins un
finding correspondant sur le service attendu. Les quinze services
multistack reproduisent les douze mêmes patterns dans d'autres stacks.
Lancez-en un avec `scripts/run-multistack-scenario.sh <stack>`, et voir
[docs/MULTISTACK.md](https://github.com/Institut-du-Numerique-Responsable/perf-sentinel-simulation-lab/blob/main/docs/MULTISTACK.md).

## Intégration GreenOps

Le daemon peut récupérer en temps réel l'intensité carbone du réseau électrique depuis Electricity
Maps pour enrichir les findings (`intensity_source: "real_time"`) et afficher
la politique de scoring configurée dans le dashboard du rapport. C'est optionnel : le
lab fonctionne très bien avec la source embarquée `annual` quand aucun jeton n'est
fourni.

Au-delà des voies proxy et Electricity Maps, le daemon ingère
l'énergie mesurée par les exporters Scaphandre (RAPL), Kepler (RAPL, par conteneur)
et Redfish (BMC). Le lab fournit pour les trois des mocks en Python stdlib, si bien que
ces voies de scrape fonctionnent sans compteurs bare-metal. perf-sentinel
0.8.2 a ajouté la divulgation périodique avec un reporting du gaspillage évitable à
deux niveaux (schéma v1.1), et la 0.8.3 a ajouté la continuité de la
couverture temporelle (schéma v1.2). Les scénarios `disclose` et `disclose-temporal`
verrouillent ces contrats.

Mise en place, différences entre sandbox et trial, réglages de configuration et preuve
visuelle : [docs/GREENOPS.md](https://github.com/Institut-du-Numerique-Responsable/perf-sentinel-simulation-lab/blob/main/docs/GREENOPS.md).

## État

Tous les jalons prévus ont été livrés :

- Un cluster k3d (CNI Cilium, NetworkPolicy zero-trust), une stack
  d'observabilité, PostgreSQL et le daemon perf-sentinel.
- 3 services cœur Java 25 + Spring Boot 4 avec des endpoints
  `/api/fault/*`, 12 scénarios k6 et le pipeline validate-findings.
- Une extension multistack : 15 services de plus sur la JVM (dont
  Kotlin + Ktor), .NET, Go, NestJS, Django, FastAPI, PHP, Ruby et Rust
  ([docs/MULTISTACK.md](https://github.com/Institut-du-Numerique-Responsable/perf-sentinel-simulation-lab/blob/main/docs/MULTISTACK.md)).
- Des backends d'énergie mesurée (Scaphandre, Kepler, Redfish) et le scoring
  carbone GreenOps
  ([docs/GREENOPS.md](https://github.com/Institut-du-Numerique-Responsable/perf-sentinel-simulation-lab/blob/main/docs/GREENOPS.md)).
- GitLab CE pour le template GitLab CI
  ([docs/GITLAB-CI.md](https://github.com/Institut-du-Numerique-Responsable/perf-sentinel-simulation-lab/blob/main/docs/GITLAB-CI.md)),
  ainsi que des scénarios pour les templates Jenkins et GitHub Actions.
- Un palier de validation des releases : le lab assure la validation avant tag de perf-sentinel,
  et chaque PASS est consigné dans le registre amont
  `release-gate/lab-validations.txt`
  ([docs/RELEASE-GATE.md](https://github.com/Institut-du-Numerique-Responsable/perf-sentinel-simulation-lab/blob/main/docs/RELEASE-GATE.md)).

## Dépannage

Erreurs courantes (port déjà utilisé, échec de pull GHCR, OOM, dashboard
vide, etc.) et correctifs : [docs/TROUBLESHOOTING.md](https://github.com/Institut-du-Numerique-Responsable/perf-sentinel-simulation-lab/blob/main/docs/TROUBLESHOOTING.md).

## Ressources

Estimation de la RAM et du CPU par composant :
[docs/RESOURCES.md](https://github.com/Institut-du-Numerique-Responsable/perf-sentinel-simulation-lab/blob/main/docs/RESOURCES.md).

## Licence

AGPL v3, alignée sur perf-sentinel. Voir [LICENSE](https://github.com/Institut-du-Numerique-Responsable/perf-sentinel-simulation-lab/blob/main/LICENSE).
