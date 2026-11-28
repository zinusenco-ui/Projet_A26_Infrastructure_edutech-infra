-- =============================================================================
--  Schéma de la base EduTech (exécuté automatiquement au 1er démarrage,
--  uniquement si le volume edutech_db_data est vide)
-- =============================================================================

CREATE TABLE programmes (
    id    SERIAL PRIMARY KEY,
    code  VARCHAR(10)  NOT NULL UNIQUE,
    nom   VARCHAR(120) NOT NULL
);

CREATE TABLE cours (
    id            SERIAL PRIMARY KEY,
    code          VARCHAR(16)  NOT NULL UNIQUE,
    titre         VARCHAR(160) NOT NULL,
    description   TEXT,
    enseignant    VARCHAR(80)  NOT NULL,
    heures        INTEGER      NOT NULL CHECK (heures > 0),
    programme_id  INTEGER      NOT NULL REFERENCES programmes(id) ON DELETE RESTRICT,
    cree_le       TIMESTAMPTZ  NOT NULL DEFAULT now()
);

CREATE INDEX idx_cours_programme ON cours(programme_id);
