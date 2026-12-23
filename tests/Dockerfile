FROM python:3.12.16-slim

COPY --from=ghcr.io/astral-sh/uv:0.9.2 /uv /bin/uv

ENV UV_LINK_MODE=copy \
    UV_PYTHON_DOWNLOADS=never

WORKDIR /app

# Seules les dépendances de test (pytest, requests) : ni fastapi ni fastembed
COPY pyproject.toml uv.lock ./
RUN --mount=type=cache,target=/root/.cache/uv \
    uv sync --frozen --no-install-project --only-group dev

COPY tests/ ./tests/

# Utilisateur non privilégié ; /reports reçoit le compte rendu (volume)
RUN useradd --create-home --uid 1000 tester \
    && mkdir /reports && chown tester:tester /reports
USER tester

ENV PATH="/app/.venv/bin:$PATH"

ENTRYPOINT ["pytest", "-v"]
