// Portail EduTech — appelle l'API via le même domaine (/api/...), conforme à la CSP.
"use strict";

const $ = (id) => document.getElementById(id);

async function getJSON(path) {
  const res = await fetch(path, { headers: { Accept: "application/json" } });
  if (!res.ok) throw new Error(`${path} → HTTP ${res.status}`);
  return res.json();
}

function setStatus(ok, text) {
  const el = $("api-status");
  el.textContent = text;
  el.className = "status " + (ok ? "status--ok" : "status--down");
}

// Construction du tableau avec textContent (jamais innerHTML) : aucune injection XSS
function renderCourses(items) {
  const tbody = $("courses");
  tbody.replaceChildren();
  for (const c of items) {
    const tr = document.createElement("tr");
    for (const value of [c.code, c.titre, c.programme, c.enseignant, c.heures]) {
      const td = document.createElement("td");
      td.textContent = value;
      tr.appendChild(td);
    }
    tbody.appendChild(tr);
  }
}

async function load() {
  try {
    const health = await getJSON("/api/health");
    setStatus(health.status === "ok", health.status === "ok" ? "API opérationnelle" : "API dégradée");
  } catch {
    setStatus(false, "API indisponible");
  }

  try {
    const [info, stats, courses] = await Promise.all([
      getJSON("/api/"),
      getJSON("/api/stats"),
      getJSON("/api/courses"),
    ]);
    $("api-host").textContent = info.host;
    $("stat-cours").textContent = stats.cours;
    $("stat-programmes").textContent = stats.programmes;
    $("stat-heures").textContent = stats.heures_totales;
    renderCourses(courses.items);
    $("error").hidden = true;
  } catch (err) {
    $("error").textContent = "Impossible de charger les données : " + err.message;
    $("error").hidden = false;
  }
}

load();
setInterval(load, 15000); // rafraîchissement : utile pour montrer une panne en démo
