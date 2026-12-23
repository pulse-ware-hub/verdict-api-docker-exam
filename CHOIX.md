# CHOIX.md : arbitrages et justifications

## 1. Image de base

- `python:3.12.16-slim`, pour l'étage de build comme pour l'étage final.
- Pas `alpine` car les dépendances (onnxruntime, via fastembed) fournissent des wheels pour `glibc`, pas pour `musl` (les deux bibliothèques C ne sont pas compatibles au niveau de l’ABI ni du chargeur dynamique). Sur Alpine, on compile ou on échoue : c'est la source de problèmes que l'énoncé demande d'éviter.
- Pas l'image complète `python:3.12` car plusieurs centaines de Mo d'outils de compilation inutiles à l'exécution.
- La version retenue est figée (`3.12.16`, et non `3.12`), parce que `python:3.12-slim` peut changer entre deux builds, alors que `uv` est lui aussi figé (`0.9.2`). Sans cela, le build n'est pas reproductible.
- `apt-get upgrade` est exécuté dans l'étage final, pour recevoir les correctifs de sécurité Debian publiés après la sortie de l'image de base.

## 2. Build multi-étapes

- **Étage `build`** : il contient `uv` et construit l'environnement virtuel (`/app/.venv`) à partir du lockfile.
- **Étage `final`** : il reçoit seulement `/app` (environnement, code, données). `uv` et le cache de téléchargement n'y entrent pas.
- **Deux `uv sync`** : le premier (`--no-install-project`) n'installe que les dépendances. Sa couche ne change que si `pyproject.toml` ou `uv.lock` change. Le second finalise l'environnement après la copie du code, qui change à chaque commit. Sans cette séparation, chaque modification d'une ligne de code réinstallerait onnxruntime et fastembed.
- **`--frozen`** : `uv` n'a pas le droit de recalculer le lockfile. L'image contient exactement les versions de `uv.lock`, et le build échoue si le lockfile ne correspond plus au `pyproject.toml`.
- **Utilisateur non privilégié** : `appuser` (uid 1000). Le dossier du cache du modèle est créé et lui est attribué dans l'image, sinon Docker le crée au nom de `root` quand on y monte un volume, et l'API ne peut plus y écrire.
- **Pas de `curl`** : le `HEALTHCHECK` utilise Python (`urllib`). Un paquet de moins dans l'image : image plus légère, moins de CVE possibles, surface d'attaque réduite.
- **`HEALTHCHECK`** : il interroge `/health` toutes les 30 s. `--start-period=80s` laisse le temps de télécharger le modèle au premier démarrage.
- **`ENTRYPOINT` en forme exec** : `uvicorn` est le processus principal et reçoit `SIGTERM` directement, ce qui permet un arrêt propre. `--host 0.0.0.0` rend l'API joignable depuis le réseau Docker : avec `127.0.0.1`, les tests échoueraient.
- **`.dockerignore`** : il exclut l'environnement local, les caches, `.env` et les secrets, pour ne pas les envoyer au démon Docker.

## 3. Volumes et bind mount

Règle suivie : volume pour l'état que Docker doit gérer, bind mount pour les fichiers que je dois voir.

| Contenu | Type | Pourquoi |
|---|---|---|
| Cache du modèle (`/home/appuser/.cache/huggingface`) | volume nommé `hf_cache` | État produit par le service. Sans lui, le modèle (220 Mo) est retéléchargé à chaque nouveau conteneur. |
| Base vectorielle (`/qdrant/storage`) | volume nommé `qdrant_storage` | État de la base. Sans lui, les 180 exemples sont perdus et réindexés à chaque `down`. |
| Compte rendu des tests (`/reports`) | bind mount `./reports` | Fichier que je dois lire et joindre au rendu, sans manipulation. |

Persistance vérifiée : après `docker compose down` (sans `-v`) puis `up`, le modèle n'est pas retéléchargé et Qdrant contient toujours ses 180 points, sans réindexation. `down -v` supprime les volumes : c'est la seule commande qui efface cet état.

Point d'attention du cours : sous Linux, si `reports/` n'existe pas avant le premier lancement, Docker le crée au nom de `root`, et l'utilisateur `tester` du conteneur de tests ne peut pas y écrire. Le dossier doit donc être créé à l'avance.

## 4. Le secret

- La clé d'API est déclarée dans `compose.yaml` avec le mécanisme `secrets:` et lue depuis `secrets/verdict_api_key.txt`. Docker la monte en lecture seule dans le conteneur, dans `/run/secrets/verdict_api_key`, où l'application la lit en priorité.
- Elle n'est pas en variable d'environnement : une variable est visible dans `docker inspect`. L'application accepte `VERDICT_API_KEY` en repli, mais cette stack ne l'utilise pas.
- Elle n'entre pas dans l'image : `secrets/*_api_key.txt` et `.env` sont exclus par `.dockerignore`, et ignorés par git (`.gitignore`). Seuls `secrets/README.md` et `.env.example` sont versionnés, sans valeur réelle.
- Le conteneur de tests reçoit le même secret : le fichier `conftest.py` le lit au même endroit que l'application.
- En CI, la clé est une valeur jetable générée à chaque run (`openssl rand`) : aucune clé réelle n'est stockée dans le dépôt ni dans les logs.

## 5. Compose

- `api` attend `qdrant` avec `depends_on` et `condition: service_healthy`. Sans cela, l'API démarre avant la base : elle reste vivante (`/health` répond) mais `/classify` renvoie 503.
- Le healthcheck de Qdrant teste l'ouverture du port 6333 avec `bash`, car l'image officielle ne contient ni `curl` ni `wget`.
- Le service `tests` est derrière le `profile` `test` : `docker compose up` lance la stack applicative seule, `--profile test` ajoute les tests.
- Les tests interrogent l'API par `http://api:8000`, le nom du service sur le réseau Docker, et non depuis la machine hôte.
- La configuration (`QDRANT_URL`, `API_PORT`) sort du fichier, dans `.env`. `.env.example` sert de modèle versionné.

## 6. Ce que le scan a révélé

Scan avec Trivy, sévérités `HIGH,CRITICAL`, option `--ignore-unfixed`. Rapport : `trivy-report.txt`.

- **Premier scan : 2 vulnérabilités HIGH**, sur `login.defs` et `passwd` (même CVE, paquet `shadow-utils`), alors qu'un correctif existait dans Debian. La cause : la couche `apt-get upgrade` provenait du cache de build et avait été construite avant la publication du correctif. Le Dockerfile était correct, c'est le cache Docker qui était périmé.
- **Correction** : reconstruction sans cache (`docker compose build --no-cache api`). Résultat : **0 vulnérabilité HIGH ou CRITICAL corrigeable**.
- **Sans `--ignore-unfixed`** : 49 vulnérabilités HIGH apparaissent, sur des paquets Debian (`libblkid1`, `libmount1`, `libsqlite3-0`, `login`, etc.). Aucun correctif n'est publié pour elles : la seule action possible serait de changer d'image de base, sans garantie. Je les accepte, et la CI refuse l'image dès qu'un correctif existe.
- **Conséquence pour la CI** : le build n'est pas reproductible à l'identique dans le temps, puisque `apt-get upgrade` reçoit de nouveaux paquets. Un scan rouge un mois plus tard n'est pas forcément une régression du code : reconstruire l'image sans cache suffit.

## 7. Chaîne d'intégration et publication

- Le workflow `.github/workflows/ci-build.yml` se lance sur un push vers la branche `examen`, ou à la main.
- **L'image est construite une seule fois** (`docker compose build api`) : c'est cette image qui est testée, scannée puis publiée. On ne publie pas un artefact différent de celui qu'on a validé.
- **Étapes** : construction, tests à travers le réseau (`--abort-on-container-exit --exit-code-from tests`), scan Trivy bloquant (`exit-code: 1`), authentification GHCR, publication.
- **Rapports conservés** : le compte rendu des tests et le rapport Trivy sont déposés comme artefacts du run.
- **Publication** : `ghcr.io/pulse-ware-hub/verdict-api`, avec les tags `1.0.0` et le SHA du commit. L'authentification utilise `GITHUB_TOKEN` avec la permission `packages: write` : aucun jeton personnel.
- Le label `org.opencontainers.image.source` (dans `compose.yaml`) rattache le package GHCR au dépôt, ce qui permet à `GITHUB_TOKEN` d'y écrire. Sans lui, la publication peut échouer avec `denied`.

## 8. Incidents et diagnostic

- **Scan rouge malgré `apt-get upgrade`** : diagnostic par `apt-cache policy passwd` dans le conteneur. La version candidate dans Debian était déjà la version corrigée, ce qui a montré que la couche venait du cache. Solution : reconstruire avec `--no-cache`.
- **Image Qdrant sans `curl`** : le healthcheck classique échoue, d'où le test de port avec `bash`.
- **Tag de base inexistant** : un tag `python:3.12.x-slim` provoque l'erreur `manifest unknown`. Il faut le tag exact d'une version publiée.
- **Erreur de syntaxe `COPY ... && ...`** : `COPY` n'est pas une commande shell, `&&` n'y existe pas. Chaque `COPY` est une instruction à part.
- **Publication refusée par GHCR** : à l'étape « Taguer et publier », `error from registry: denied`, puis `Process completed with exit code 1`.
  - **Vérification** : le package `verdict-api` existait déjà (https://github.com/pulse-ware-hub?tab=packages, puis `verdict-api` > `Package settings`), avec le rôle `Admin`.
  - **Cause** : le dépôt n'avait pas le droit d'écrire dans ce package existant. Le label et `packages: write` ne suffisaient pas.
  - **Correction** : dans les accès Actions du package, rôle `Write` pour le dépôt `verdict-api-docker-exam`, puis relance du job.
  - **Résultat** : le run relancé est vert, l'image est publiée.