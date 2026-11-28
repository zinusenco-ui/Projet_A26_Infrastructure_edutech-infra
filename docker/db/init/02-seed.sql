-- Données de démonstration (noms d'enseignants fictifs)

INSERT INTO programmes (code, nom) VALUES
    ('420.B0', 'Techniques de l''informatique'),
    ('410.B0', 'Techniques de la logistique du transport'),
    ('200.B0', 'Sciences de la nature');

INSERT INTO cours (code, titre, description, enseignant, heures, programme_id) VALUES
    ('420-3R4-VL', 'Administration des réseaux',
     'Services réseau Linux : DNS, DHCP, LDAP, Samba, pare-feu.', 'A. Gagnon', 60,
     (SELECT id FROM programmes WHERE code = '420.B0')),
    ('420-4S5-VL', 'Sécurité des systèmes',
     'Durcissement, journalisation, gestion des vulnérabilités.', 'M. Tremblay', 75,
     (SELECT id FROM programmes WHERE code = '420.B0')),
    ('420-2W4-VL', 'Développement web',
     'HTML, CSS, JavaScript et API REST.', 'S. Roy', 60,
     (SELECT id FROM programmes WHERE code = '420.B0')),
    ('420-5C6-VL', 'Infonuagique et conteneurs',
     'Docker, orchestration, Infrastructure as Code.', 'J. Côté', 90,
     (SELECT id FROM programmes WHERE code = '420.B0')),
    ('410-2A3-VL', 'Chaîne d''approvisionnement',
     'Planification et gestion des flux logistiques.', 'L. Bouchard', 45,
     (SELECT id FROM programmes WHERE code = '410.B0')),
    ('201-NYA-05', 'Calcul différentiel',
     'Limites, dérivées et applications.', 'É. Lavoie', 75,
     (SELECT id FROM programmes WHERE code = '200.B0'));
