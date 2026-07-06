# Modelling Energymarkets

Dieses Projekt verbindet reale Marktdaten mit deterministischen und stochastischen Optimierungsmodellen, um Erzeugung, Preisbildung und Marktverhalten im deutschen Stromsystem greifbar zu machen. Von der Rohdatenaufbereitung über die Optimierungsmodelle bis zur interaktiven Visualisierung deckt es die komplette Pipeline eines quantitativen Energiemarkt-Projekts ab.

# Datenbasis
6 Jahre stündliche Marktdaten (2020–2026) aller 4 deutschen Übertragungsnetzbetreiber (50Hertz, Amprion, TenneT, TransnetBW):

- Erzeugung
- Netzlast
- Day-Ahead-Preise
- Installierte Leistung

# Features

*Datenintegration:* Aufbereitung und Harmonisierung von 6 Jahren stündlicher Rohdaten aller 4 ÜNB zu einer konsistenten Zeitreihenbasis
*Deterministische Optimierung:* Kostenminimierung, Wohlfahrtsmaximierung und Modellierung strategischen Bieterverhaltens, umgesetzt mit JuMP/Gurobi
*Stochastische Optimierung:* mehrstufige Entscheidungsmodelle unter Unsicherheit via Stochastic Dual Dynamic Programming (SDDP.jl)
*Ökonomische Kalibrierung:* inverse Nachfragefunktionen, abgeleitet aus historischen Preis- und Lastdaten über Preiselastizitäten
*Interaktives Dashboard:* Visualisierung von Marktdaten und Optimierungsergebnissen mit Makie/GLMakie

# Komponenten

| Bereich | Beschreibung |
|---|---|
| Datenpipeline | Einlesen, Bereinigen und Harmonisieren der ÜNB-Rohdaten zu einheitlichen Zeitreihen |
| Deterministisches Marktmodell | JuMP/Gurobi-Modell für kostenminimalen Dispatch, Wohlfahrtsmaximierung und Bieterverhalten |
| Stochastisches Modell | Mehrstufige Optimierung unter Unsicherheit mit SDDP.jl |
| Nachfragekalibrierung | Ableitung inverser Nachfragefunktionen aus historischen Preis-/Lastdaten |
| Dashboard | Interaktive Exploration von Daten und Ergebnissen mit Makie/GLMakie |
