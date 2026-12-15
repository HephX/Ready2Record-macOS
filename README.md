# Ready2Record

Gesprächsrecorder für macOS mit Audioaufnahmen als M4A und manuellen Meeting-Fensteraufnahmen als MP4. Die App enthält eine Aufnahmeübersicht, einen Player und lokale Transkription.

Der Aufnahmeansatz ist von [QuickRecorder](https://github.com/lihaoyun6/QuickRecorder) abgeleitet (AGPL-3.0, siehe `LICENSE`). Systemaudio wird mit einem Core-Audio-Process-Tap erfasst.

## Bauen und starten

Voraussetzung: macOS 14.2 oder neuer und installierte Apple Command Line Tools.

```bash
./build.sh
open build/Ready2Record.app
```

Das App-Icon wird bei jedem Build automatisch in das App-Bundle übernommen. Die
gewählte Vorlage liegt in `Resources/AppIcon.png`, das fertige macOS-Icon in
`Resources/AppIcon.icns`. Für den normalen Build ist keine Bildkonvertierung nötig.

Nach einem Update die laufende App beenden und die aktuelle Version bauen/starten:

```bash
git pull --ff-only && ./build.sh && open build/Ready2Record.app
```

`git pull` aktualisiert die Projektdateien; der Build aktualisiert das App-Bundle
einschließlich Dock- und Finder-Icon. Gestartet wird die App im Ordner `build`.

Die App fragt bei der ersten Nutzung nach den erforderlichen Audio-Berechtigungen. Die Aufnahme startet per Button. Der Build verwendet standardmäßig eine Ad-hoc-Signatur; mit `SIGN_ID="Apple Development: …" ./build.sh` lässt sich ein eigenes vorhandenes Zertifikat verwenden.

## Meeting mit Video aufnehmen

Über den Pfeil neben **Manuell aufnehmen** lässt sich **Meeting mit Video** auswählen. Ready2Record merkt sich den Modus. Ein Klick auf den Aufnahmebutton startet die Fenstersuche. Bei genau einem erkennbaren Teams- oder Meet-Fenster startet die Aufnahme direkt. Bei mehreren oder unklaren Treffern erscheint die Fensterauswahl. Für die Erkennung benötigt Ready2Record die macOS-Berechtigung zur Bildschirmaufnahme.

Für Teams oder Meet im Browser empfiehlt sich ein eigenes Meeting-Fenster. Ein Tabwechsel im aufgenommenen Fenster ist im Video sichtbar. Die Tonspur enthält das Standardmikrofon und den Ton der ausgewählten App, einschließlich anderer hörbarer Tabs desselben Browsers. Die Stummschaltung im Meeting steuert das Mikrofon von Ready2Record nicht.

**Aufnahme stoppen** oder das Schließen des aufgenommenen Fensters speichert die MP4 in der Bibliothek. Dort lässt sie sich abspielen und lokal transkribieren. **Session starten** verwendet weiterhin die Audioaufnahme für native Anrufe.

## Audiokonvertierung prüfen

Der ausführbare Selbsttest benötigt kein XCTest und keine Aufnahme von Mikrofon oder Systemaudio:

```bash
./Tools/run_audio_selftest.sh
```

Das Skript kompiliert die tatsächlichen Produktionsdateien `AudioSampleBufferConversion.swift`, `TrackWriter.swift` und `RecorderError.swift` gemeinsam mit dem Testcode. Es prüft:

- Float32-Stereo mit verschachtelten und getrennten Kanälen, jeweils mit Signal und gültiger Stille.
- Framezahl, Zeitstempel, Datenbereitschaft und unverändertes PCM-Format.
- Alle Samples beider Kanäle, nachdem die ursprünglichen Eingabepuffer überschrieben und freigegeben wurden.
- Die Ablehnung unvollständiger oder widersprüchlicher Pufferlayouts.
- Das Schreiben mehrerer PCM-Puffer mit dem echten TrackWriter sowie das vollständige Decodieren der erzeugten M4A-Datei mit Audiosignal auf beiden Kanälen.

Bei einem fehlgeschlagenen Check endet der Test mit einem Fehlerstatus. Temporäre Testdateien werden anschließend entfernt. Mit einem verfügbaren XCTest-SDK führt `swift test` dieselben Prüfungen aus.

Ein bestandener Selbsttest prüft die Konvertierung und das Schreiben. Für eine vollständige Aufnahmeprüfung auf dem Ziel-Mac muss zusätzlich eine kurze Aufnahme mit hörbarem Audio aus einer anderen App und der eigenen Stimme erfolgen. Danach die Datei anhören und eine zweite Aufnahme starten. So werden auch der tatsächliche Process-Tap, die Berechtigungen und das Stoppen/erneute Starten geprüft.

## Aufnahmen, Transkripte und Notizen

- Aufnahmen liegen als `<Name>.m4a` oder `<Name>.mp4` in `~/Music/Ready2Record/Audio/`.
- Transkripte: `~/Music/Ready2Record/Transkripte/<Name>.txt`
- Notizen: `~/Music/Ready2Record/Notizen/<Name>.txt`
- Zwischenaufnahmen bei Fehlern: `~/Music/Ready2Record/.zwischenaufnahmen/`

Unter **Ready2Record → Einstellungen … → Speicherort** (oder über **Einstellungen** unten links) lässt sich ein anderer Stammordner auswählen. Der native Ordnerdialog
speichert die Auswahl dauerhaft. Neue Aufnahmen, Transkripte, Notizen und Zwischenaufnahmen
liegen dort in derselben Unterordnerstruktur. **Standard wiederherstellen** wechselt
zurück zu `~/Music/Ready2Record`.

Beim Wechsel des Stammordners wird die vorhandene Ordnerstruktur am neuen Ziel unter Audio, Transkripte und Notizen angelegt – auch wenn die Ordner noch leer sind. Vorhandene Aufnahmen werden dabei weder verschoben noch kopiert oder gelöscht. Die Übersicht
zeigt den aktuell gewählten Ordner; ältere Aufnahmen werden durch erneute Auswahl
ihres bisherigen Ordners wieder sichtbar. Umbenennen ändert Audio, Transkript und Notiz gemeinsam am ursprünglichen Speicherort.

Während Aufnahme, Transkription oder Einrichtung ist ein Ordnerwechsel gesperrt.
Ist der gespeicherte Ordner nicht erreichbar oder nicht beschreibbar, erscheint ein
Hinweis. Neue Aufnahmen starten erst wieder, wenn der Ordner erreichbar ist oder in
den Einstellungen ein anderer Ordner bzw. der Standard gewählt wurde. Es erfolgt
kein stiller Wechsel des Speicherorts.

Für Entwickler bleibt `R2R_RECORDINGS_DIR` als temporäre Vorgabe möglich. Bei dieser
Vorgabe ist die Ordnerauswahl in den Einstellungen deaktiviert; die gespeicherte
Nutzerauswahl bleibt unverändert.

### Kurze Aufnahmen automatisch löschen

Unter **Einstellungen → Aufnahme & Speicher** lässt sich **Kurze Aufnahmen automatisch löschen**
per Häkchen aktivieren. Die Option ist anfangs ausgeschaltet. Der Regler reicht in
5-Sekunden-Schritten von 5 Sekunden bis 5 Minuten. Voreingestellt sind 15 Sekunden.

Die Einstellung gilt ab dem nächsten Aufnahmestart für automatische Anrufe, manuelle
Audioaufnahmen und Meeting-Videos. Ausschlaggebend ist die Länge der fertigen Datei.
Bei einer Grenze von 15 Sekunden wandert eine kürzere Aufnahme in den macOS-Papierkorb,
ab genau 15 Sekunden bleibt sie in der Bibliothek. Bereits vorhandene Aufnahmen bleiben
unverändert. Wenn die Dauer unbekannt oder der Papierkorb nicht verfügbar ist, wird
die Aufnahme mit einem Hinweis gespeichert.

## Bibliothek organisieren

Die linke Spalte zeigt **Alle Aufnahmen**, den **Eingang** und eigene Ordner.
Unter jedem Ordner steht die Anzahl der Aufnahmen; bei Unterordnern werden direkte
und gesamte Anzahl unterschieden. Das kompakte Sortiermenü bietet **Name** (A–Z),
**Dauer** (längste zuerst) und **Neueste**. Die Auswahl bleibt nach Neustarts erhalten.

Mit **Filter** neben dem Suchfeld lassen sich einzelne Tage auch über mehrere Monate
hinweg auswählen. Punkte markieren Tage mit Aufnahmen im aktuellen Ordner, die zur
Namenssuche passen. Maßgeblich ist das Datum in der Aufnahmeliste. Unter
**Gesprächsdauer** legen Sie mit dem linken Griff die Mindestdauer und mit dem
rechten die Höchstdauer fest. Die Skala beginnt bei 10 Sekunden. Bis 2 Minuten
rastet der Regler alle 10 Sekunden ein, bis 10 Minuten alle 30 Sekunden und
danach in Minutenschritten. Die angezeigten Grenzen zählen mit.
Steht der rechte Griff auf **20+ Min.**, bleibt die Höchstdauer offen.
Ziehen Sie beide Griffe ganz nach rechts, um nur Gespräche über 20 Minuten
anzuzeigen. Das × neben der Dauer hebt die Zeitgrenzen auf und behält die
Tagesauswahl bei. Ohne Dauerfilter sind auch Aufnahmen unter 10 Sekunden sichtbar.
Bei aktiver Zeitgrenze erscheinen Aufnahmen, sobald ihre Dauer bekannt ist und passt.
**Anwenden** übernimmt die Auswahl für dieses Fenster. Über das × unter dem Suchfeld
lässt sich jeder Filter einzeln entfernen. Eine neue Aufnahme oder ein Wechsel des
Speicherorts setzt Suche und Filter zurück.

Mit **Neuer Ordner** lassen sich auch Unterordner anlegen. Neue Aufnahmen landen
zunächst im Eingang. Über **Auswählen** mehrere Aufnahmen per einfachem Klick markieren; **Alle auswählen**
markiert alle Aufnahmen der aktuellen Ansicht. Außerhalb dieses Modus ist nur eine Aufnahme auswählbar, auch mit ⌘/⇧. **Fertig** reduziert die Auswahl auf eine Aufnahme.
Zum Verschieben eine Aufnahme auf den Zielordner oder **Eingang** in der linken Seitenleiste ziehen. Im Auswahlmodus nimmt das Ziehen einer markierten Aufnahme die ganze Auswahl mit; eine nicht markierte Aufnahme wird allein verschoben. Alternativ bleiben das Ordnersymbol und **Verschieben …** im Kontextmenü verfügbar.

Per Rechtsklick auf einen eigenen Ordner lässt er sich im Finder öffnen, umbenennen
oder nach Bestätigung mit allen Unterordnern, Aufnahmen, Transkripten und Notizen in den
Papierkorb verschieben. Eingang und Bibliothekswurzel sind davon ausgenommen.

Audio, vorhandenes Transkript und Notiz werden gemeinsam verschoben. Die Ordner liegen
spiegelgleich unter `Audio/`, `Transkripte/` und bei vorhandenen Notizen `Notizen/`; später erstellte Transkripte landen
automatisch im passenden Unterordner. Namenskonflikte werden ohne Überschreiben
abgewiesen. Während Aufnahme oder Transkription sind Verschiebevorgänge gesperrt.

Die Oberfläche nutzt auf macOS 26 und neuer natives Liquid Glass, auf älteren
Versionen macOS-Materialien. Hell/Dunkel/System und „Transparenz reduzieren“ werden
berücksichtigt.

## Notizen und Transkriptansicht

Für Aufnahmen ohne Transkript stehen im Abschnitt **Transkript** zwei Aktionen zur Wahl.
**Transkribieren** startet die lokale Spracherkennung. Über **Transkript einfügen**
können Sie bereits vorhandenen Text mit **⌘V** einfügen, bearbeiten und speichern.
Dafür ist kein Sprachmodell erforderlich. **Abbrechen** verwirft den Entwurf.
Über das Stift-Symbol lässt sich der gespeicherte Text bearbeiten. Der kreisförmige
Pfeil startet eine neue Transkription der Aufnahme.

Unter dem Transkript steht die Notiz zur ausgewählten Aufnahme. Sie können direkt in das Textfeld schreiben und mit dem Speicher-Icon oben rechts speichern.
Ungespeicherte Eingaben bleiben beim Wechsel der Aufnahme erhalten; über das Kontextmenü
des Speicher-Icons lassen sich Änderungen verwerfen.
Notizen werden lokal als UTF-8-Text gespeichert, mit demselben Basisnamen und
Unterordner wie die Aufnahme. Umbenennen, Verschieben und Papierkorb-Aktionen
beziehen die Notizen mit ein. Bestehende Aufnahmen benötigen keine Migration.
Während der Notizbearbeitung bleiben Speicherort und Dateizuordnung gesperrt.

**Transkript** und **Notiz** lassen sich unabhängig über ihren Titel auf- und
zuklappen. Der Kopierknopf rechts im Transkriptkopf kopiert den gesamten Text,
auch wenn der Abschnitt zugeklappt ist.

## Lokale Transkription

Die fertige App bringt eine eigenständige Python-3.12-Runtime und alle binären
Abhängigkeiten mit. Beim ersten Klick auf **Transkribieren** führt ein nativer
Dialog durch den einmaligen Modelldownload. Danach startet dieselbe Aufnahme
automatisch. Audio bleibt lokal; nur Modelldateien werden von Hugging Face geladen.
Python, Homebrew, Git oder Entwicklerwerkzeuge sind auf dem Nutzer-Mac nicht nötig.

Das Modell und Setup-Daten liegen unter
`~/Library/Application Support/Ready2Record/{models,transcription}`.
Vor jeder Transkription erfolgen ein Offline-Selbsttest und eine Modellprüfung.
Beim Prüfen und Laden des Modells zeigt die App den aktuellen Schritt an.
Danach zeigen der Balken im Transkriptbereich und die Prozentangabe in der Liste,
bis zu welcher Stelle der Aufnahme die Spracherkennung gekommen ist. Die Anzeige
aktualisiert sich abschnittsweise und erreicht 100 % erst nach erfolgreichem Speichern.
Abgebrochene Downloads können erneut gestartet werden; intakte Dateien werden
wiederverwendet. Ein alter Standard-Hugging-Face-Cache wird nach Prüfsummenprüfung
übernommen. Die alte venv wird nicht mehr ausgeführt oder gelöscht.

Beim Build lädt `scripts/package-transcription.sh` eine per SHA-256 fixierte
Python-Build-Standalone-Distribution und installiert ausschließlich binäre Wheels
mit den Versionen aus `transcriber/requirements.txt`. Der Build benötigt Netzwerk,
endet bei fehlenden Wheels mit einem Fehler und baut für die Architektur des
Build-Macs. `setup_transcription.sh` ist nur noch ein optionaler Entwickler-Aufruf
des bereits gebündelten Helpers nach `./build.sh`.

`transcriber/transcribe.py` verwendet faster-whisper mit `small`, CPU/int8, `beam_size=5` und Sprachaktivitätserkennung; adaptiert aus [HephX/transcripter](https://github.com/HephX/transcripter). Der Erweiterungspunkt nach erfolgreichem Speichern einer Aufnahme ist `Recorder.onRecordingSaved` in `Sources/Ready2Record/Recorder.swift`.

Die Ordnerliste scrollt unabhängig vom festen Aktionsbereich unten links. Unter
**Neuer Ordner** bleiben Session, manuelle Aufnahme, Einstellungen und Version
sichtbar. Aufnahme- und Fehlerstatus erscheinen dort bei Bedarf; die Ruheanzeige
„Bereit“ und die frühere fensterbreite untere Leiste entfallen.


Beim manuellen Start lässt sich das Warten auf Audiosignale über **Abbrechen** beenden.
Während einer laufenden Aufnahme speichert **Aufnahme stoppen** das Ergebnis;
**Abbrechen** verwirft die Aufnahme nach Bestätigung.
Eine aktive Session zeigt einen dezent pulsierenden roten Punkt und ihren Status direkt
im Session-Button. Bei aktivierter macOS-Option „Bewegung reduzieren“ bleibt der Punkt ruhig.

### Diagnose bei Problemen

Unter **Einstellungen → Diagnose** lässt sich „Erweiterte Diagnose aktivieren“ einschalten (standardmäßig aus). Anschließend das Problem erneut auslösen und mit „Protokoll exportieren …“ eine JSONL-Datei speichern. Die Einstellung bleibt nach einem Neustart erhalten. Ausschalten beendet die zusätzliche Protokollierung sofort; „Protokoll löschen“ entfernt die gespeicherten Diagnoseprotokolle.

Die lokalen Protokolle liegen in `~/Library/Logs/Ready2Record/`, sind auf zwei Dateien mit jeweils etwa 1 MB begrenzt und enthalten Zeitpunkte, App-/macOS-Version, Architektur, Ablaufereignisse sowie Fehlercodes und Quellcodepositionen. Audioinhalte, Transkripte, Notizen, Aufnahme-Dateinamen, vollständige Pfade und rohe Transkriptionsausgaben werden nicht aufgenommen. Es erfolgt kein automatischer Upload. Bereits vorhandene technische Audio-Timing-Dateien zur Wiederherstellung bleiben von diesem Schalter unberührt.
