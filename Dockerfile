# ---- Étage 1 : build ----
FROM python:3.12.16-slim AS build

# uv copié depuis son image officielle, à une version figée
COPY --from=ghcr.io/astral-sh/uv:0.9.2 /uv /bin/uv

# Réglages uv, adaptés au conteneur
ENV UV_COMPILE_BYTECODE=1 \
    UV_LINK_MODE=copy \
    UV_PYTHON_DOWNLOADS=never

WORKDIR /app

# - Étape 1 : les dépendances, sans le code en cache.
# Cette couche est en cache et ne change que si le lockfile change.
COPY pyproject.toml uv.lock ./
RUN --mount=type=cache,target=/root/.cache/uv \
    uv sync --frozen --no-install-project --no-dev

# - Étape 2 : le code de l'application
COPY app/ ./app/
COPY data/ ./data/

# Finalisation avec le code copié (installation rapide, dépendances déjà là)
RUN --mount=type=cache,target=/root/.cache/uv \
    uv sync --frozen --no-dev

# ---- Étage 2 : image finale ----
FROM python:3.12.16-slim AS final

# Un utilisateur non privilégié
RUN useradd --create-home --uid 1000 appuser

# Le volume du cache de modèles se monte ici.
# Le dossier doit exister et appartenir à appuser,
# sinon Docker le crée au nom de root.
RUN mkdir -p /home/appuser/.cache/huggingface \
    && chown -R appuser:appuser /home/appuser/.cache

WORKDIR /app

# On copie depuis l'étage 1 build l'environnement virtuel, le code et les données.
COPY --from=build --chown=appuser:appuser /app /app

# L'environnement virtuel dans le PATH (uvicorn, python), et le cache du modèle dans le home
# de l'utilisateur (on n'est plus root, donc plus de /root/.cache).
ENV PATH="/app/.venv/bin:$PATH" \
    HF_HOME=/home/appuser/.cache/huggingface

# Mises à jour de sécurité Debian
RUN apt-get update && apt-get upgrade -y \
    && rm -rf /var/lib/apt/lists/*

# Basculement sur l'utilisateur non privilégié
USER appuser

# Documente le port d'écoute de l'API. N'ouvre rien (ports : dans compose)
EXPOSE 8000

# Docker interroge /health toutes les 30 s
# start-period laisse le temps de télécharger le modèle au 1er démarrage.
# Python plutôt que curl : rien de plus à installer dans l'image.
HEALTHCHECK --interval=30s --timeout=3s --start-period=80s --retries=3 \
    CMD ["python", "-c", "import urllib.request,sys; sys.exit(0 if urllib.request.urlopen('http://localhost:8000/health', timeout=2).status == 200 else 1)"]

# Forme exec: uvicorn est le processus principal et reçoit directement SIGTERM,
# donc l'arrêt du conteneur est propre.
# Écoute du port 8000 sur 0.0.0.0 : joignable depuis le réseau Docker
ENTRYPOINT ["uvicorn", "app.main:app", "--host", "0.0.0.0", "--port", "8000"]
