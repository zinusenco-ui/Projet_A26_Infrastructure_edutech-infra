# =============================================================================
#  API EduTech — image multi-étapes (les outils de build ne vont pas en prod)
# =============================================================================

# --- Étape 1 : installation des dépendances ---
FROM python:3.12-slim AS builder
WORKDIR /build
COPY requirements.txt .
RUN pip install --no-cache-dir --prefix=/install -r requirements.txt

# --- Étape 2 : image d'exécution minimale ---
FROM python:3.12-slim

LABEL org.opencontainers.image.title="edutech-api" \
      org.opencontainers.image.description="API backend du portail EduTech Campus"

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1

# Utilisateur dédié sans shell ni répertoire personnel
RUN groupadd --gid 10001 app \
 && useradd --uid 10001 --gid app --no-create-home --shell /usr/sbin/nologin app

COPY --from=builder /install /usr/local
WORKDIR /app
COPY --chown=root:root app/ ./app/

USER 10001:10001
EXPOSE 8000

HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
  CMD python -c "import urllib.request; urllib.request.urlopen('http://127.0.0.1:8000/health', timeout=3)" || exit 1

# --proxy-headers : récupère l'IP réelle du client transmise par nginx.
# L'API n'est joignable QUE depuis nginx (réseau app_net interne), d'où "*".
CMD ["uvicorn", "app.main:app", "--host", "0.0.0.0", "--port", "8000", \
     "--proxy-headers", "--forwarded-allow-ips", "*", "--no-server-header"]
