# Close-Namen für Aufnahmen

In Ready2Record unter Einstellungen → Close einen eigenen Close-API-Schlüssel eingeben und „Verbinden“ wählen. Den Schlüssel in Close unter Settings → Developer → API Keys erstellen. Verwende den Benutzer, der auch im Browser anruft. Ready2Record speichert den Schlüssel im macOS-Schlüsselbund; Einstellungen enthalten nur Aktivierung, Benutzer-ID und zuletzt zugeordnete Anruf-IDs. Die Verbindung lässt sich abschalten oder entfernen.

Close muss externe Anrufe über „Andere Anruf-App verwenden“ protokollieren. Die vorhandene native Session-Erkennung oder manuelle Aufnahme bleibt erforderlich: Diese Integration startet keine Aufnahme. Nach dem Speichern lautet der Name beispielsweise `Musterfirma – Anna Beispiel – 2026-10-21 14-30-00.m4a`.

Fehlt ein eindeutiger Kontakt, wird zunächst mit Lead und Datum/Uhrzeit gespeichert. Anschließend erscheint eine Auswahl der benannten Kontakte dieses Leads. Die Auswahl benennt Audio, vorhandenes Transkript und Notiz gemeinsam um. „Ohne Kontakt behalten“ lässt den Lead-/Datumsnamen bestehen. Die Auswahl ist nur für die laufende App-Sitzung vorgemerkt; beim Beenden bleibt die bereits gespeicherte Aufnahme erhalten. Falls die Datei zwischenzeitlich verschoben oder der Speicherort gewechselt wurde, erscheint eine Fehlermeldung; dann überspringen und bei Bedarf in der Bibliothek umbenennen.

## Zuordnung und Grenzen

- Nur ausgehende externe Aktivitäten des verbundenen Benutzers werden berücksichtigt.
- Zwei Abfragen, im Abstand von fünf Sekunden nach Aufnahmestart, suchen Aktivitäten zwischen 90 Sekunden vor und fünf Sekunden nach dem Start. Aktivitätszeit und Erstellzeit müssen höchstens 15 Sekunden auseinanderliegen.
- Die zeitliche Zuordnung ist eine Heuristik, kein Nachweis einer verbundenen Telefonverbindung. Eine einzelne zeitnahe, aber nicht zugehörige Aktivität kann falsch passen. Mehrere passende Aktivitäten, fehlende Namen oder Netzwerkfehler führen zum bisherigen Datumsnamen.
- Eindeutige Kontakt-ID hat Vorrang. Ohne ID wird nur eine eindeutige internationale Telefonnummer verglichen. Keine Schätzung anhand des ersten Kontakts oder lokaler Nummern. Fehlen beide Angaben, erfolgt die Auswahl nach dem Gespräch.
- Bereits erfolgreich gespeicherten Aufnahmen zugeordnete Anruf-IDs werden begrenzt gespeichert, damit ein weiterer Aufnahmestart denselben Eintrag nicht erneut verwendet.
- Lange Verzögerungen beim Annehmen, verspätet protokollierte Anrufe und andere Anrufwege können ohne Zuordnung bleiben. Ein kurzer Anruf kann beim Speichern auf die noch laufenden, zeitlich begrenzten Abfragen warten.
- Vorhandene Aufnahmen werden nicht automatisch nachträglich umbenannt. Namenskollisionen erhalten einen nummerierten Zusatz.

## Daten und Sicherheit

Ausschließlich GET-Anfragen an `https://api.close.com/api/v1/`, mit kurzlebigen Sessions ohne Cookie-/Antwortcache. Weiterleitungen werden abgelehnt. Keine Schreibzugriffe auf Close; keine Übertragung von Audio, Transkripten oder Notizen. Der API-Schlüssel kann grundsätzlich weitergehende Close-Rechte besitzen, die diese Integration nicht nutzt. Namen und Schlüssel gelangen nicht in Diagnoseprotokolle. Ad-hoc signierte Testbuilds können zusätzliche macOS-Schlüsselbundabfragen verursachen.

## Prüfung

`bash Tools/run_close_integration_selftest.sh` prüft mit injizierten HTTP-Antworten und temporären Dateien Benutzer-/Zeitfilter, Mehrdeutigkeit, Kontaktwahl, sichere Namen, reine GET-Anfragen, Zugangsdaten-Isolation, Abbruch, Ratenbegrenzung und gekoppelte Umbenennung mit Operationssperre. Es benötigt weder echte Zugangsdaten noch einen Anruf.

Die geprüften realen externen Close-Aktivitäten enthielten Lead-Zuordnung, aber keine Kontakt-ID oder angerufene Nummer. Ein vollständiger echter Browser → Mac/iPhone → Aufnahme → Close-Zuordnung-Test mit dem vom Nutzer in der App hinterlegten Schlüssel steht noch aus.

Quellen: [Externe Anrufe](https://help.close.com/feature-guide/calling/initiating-calls-from-the-web-app), [API-Schlüssel](https://help.close.com/integrations/api-keys-oauth), [Call API](https://developer.close.com/api/resources/activities/calls/list).

Nach dem Verbinden zeigt der Close-Bereich einen grünen Haken und den Namen des Kontos zum API-Schlüssel. „Verbindung testen“ überprüft den gespeicherten Zugang erneut über die Benutzerabfrage; es startet keinen Anruf und keine Aufnahme. Ein Fehler ersetzt den grünen Haken durch einen Hinweis, ohne den Schlüssel zu löschen. Der angezeigte Status ist das gespeicherte Ergebnis der letzten Prüfung, keine permanente Erreichbarkeitsprüfung. Bereits eingerichtete Verbindungen laden einen noch fehlenden Namen beim Öffnen des Bereichs nach.
