"""API backend EduTech Campus.

Expose le catalogue des cours stocké dans PostgreSQL.
Accessible uniquement via le reverse proxy nginx :
  - https://portail.edutech.local/api/...
  - https://api.edutech.local/...
"""

import logging
import os
import socket
from contextlib import asynccontextmanager
from pathlib import Path

from fastapi import FastAPI, HTTPException
from fastapi.responses import JSONResponse
from psycopg.conninfo import make_conninfo
from psycopg.rows import dict_row
from psycopg_pool import ConnectionPool

logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s: %(message)s")
log = logging.getLogger("edutech-api")

APP_VERSION = "1.0.0"


def read_secret(file_env: str) -> str:
    """Lit un secret monté par Docker (/run/secrets/...). Jamais en variable d'env."""
    path = os.environ.get(file_env)
    if not path or not Path(path).is_file():
        raise RuntimeError(f"Secret introuvable : variable {file_env} non définie ou fichier absent")
    return Path(path).read_text(encoding="utf-8").strip()


CONNINFO = make_conninfo(
    host=os.environ.get("DB_HOST", "db"),
    port=os.environ.get("DB_PORT", "5432"),
    dbname=os.environ["DB_NAME"],
    user=os.environ["DB_USER"],
    password=read_secret("DB_PASSWORD_FILE"),
    connect_timeout=3,
    application_name="edutech-api",
)

pool = ConnectionPool(CONNINFO, min_size=1, max_size=5, open=False, kwargs={"row_factory": dict_row})


@asynccontextmanager
async def lifespan(_app: FastAPI):
    pool.open(wait=False)  # ne bloque pas le démarrage si la BD redémarre
    log.info("Pool PostgreSQL ouvert")
    yield
    pool.close()
    log.info("Pool PostgreSQL fermé")


# Documentation interactive désactivée en production (réduit la surface d'attaque
# et évite de charger des scripts externes interdits par la CSP).
app = FastAPI(
    title="EduTech Campus API",
    version=APP_VERSION,
    docs_url=None,
    redoc_url=None,
    openapi_url=None,
    lifespan=lifespan,
)


@app.get("/")
def info():
    """Informations de service (le nom d'hôte = ID du conteneur, utile en démo)."""
    return {"service": "edutech-api", "version": APP_VERSION, "host": socket.gethostname()}


@app.get("/health")
def health():
    """Sonde de santé : vérifie aussi la connectivité à la base de données."""
    try:
        with pool.connection(timeout=3) as conn:
            conn.execute("SELECT 1")
        return {"status": "ok", "database": "ok"}
    except Exception as exc:  # noqa: BLE001 - on veut capturer toute panne BD
        log.warning("Healthcheck BD en échec : %s", exc)
        return JSONResponse(status_code=503, content={"status": "degraded", "database": "unreachable"})


@app.get("/courses")
def list_courses():
    """Liste des cours avec leur programme."""
    with pool.connection() as conn:
        rows = conn.execute(
            """
            SELECT c.id, c.code, c.titre, c.enseignant, c.heures,
                   p.code AS programme_code, p.nom AS programme
            FROM cours c
            JOIN programmes p ON p.id = c.programme_id
            ORDER BY c.code
            """
        ).fetchall()
    return {"count": len(rows), "items": rows}


@app.get("/courses/{course_id}")
def get_course(course_id: int):
    """Détail d'un cours (requête paramétrée : aucune injection SQL possible)."""
    with pool.connection() as conn:
        row = conn.execute(
            """
            SELECT c.id, c.code, c.titre, c.description, c.enseignant, c.heures,
                   p.code AS programme_code, p.nom AS programme
            FROM cours c
            JOIN programmes p ON p.id = c.programme_id
            WHERE c.id = %s
            """,
            (course_id,),
        ).fetchone()
    if row is None:
        raise HTTPException(status_code=404, detail="Cours introuvable")
    return row


@app.get("/stats")
def stats():
    """Statistiques simples affichées sur le portail."""
    with pool.connection() as conn:
        row = conn.execute(
            """
            SELECT (SELECT count(*) FROM cours)      AS cours,
                   (SELECT count(*) FROM programmes) AS programmes,
                   (SELECT coalesce(sum(heures), 0) FROM cours) AS heures_totales
            """
        ).fetchone()
    return row
