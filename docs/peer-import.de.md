# Entwurf: Zertifikate von einer anderen NAS

Stand: Entwurf, nur in Testversionen. [English version](peer-import.md)

## Ziel

Eine NAS mit Advanced ACME (die *empfangende NAS*) übernimmt Zertifikate, die
Advanced ACME auf einer anderen NAS (der *Quell-NAS*) bezieht, und installiert
sie in ihrem eigenen DSM. Erneuerungen kommen von selbst nach.

Sinnvoll, wenn:

- der Zertifikatsanbieter nur ein Zertifikat erlaubt (etwa ein
  Wildcard-Platz in einem IONOS-Vertrag),
- der DNS-API-Schlüssel nur auf einer NAS liegen soll,
- mehrere Geräte genau dasselbe Zertifikat brauchen.

Wo jede NAS ihr eigenes Zertifikat bekommen kann (Let's Encrypt, ZeroSSL),
bleibt das der einfachere Weg.

## Warum nicht der synology_dsm-Hook von acme.sh zur anderen NAS?

acme.sh kann auf eine andere DiskStation deployen (`SYNO_HOSTNAME`). Dafür
speichert es auf der Quelle Benutzername und Passwort eines Administrators der
anderen NAS (base64, lesbar wie Klartext) und bei erzwungener
2-Faktor-Anmeldung zusätzlich ein Gerätetoken oder den TOTP-Schlüssel, womit
beide Faktoren in einer Datei liegen. DSM kennt keine Rolle, die nur
Zertifikate installieren darf: Wer diese Datei liest, beherrscht die andere
NAS. Voreingestellt ist `SYNO_SCHEME` `http`.

Dieser Entwurf geht umgekehrt vor: Nirgends werden Zugangsdaten eines anderen
Geräts gespeichert.

## Grundsätze

1. **Die empfangende NAS holt ab.** Die Quell-NAS meldet sich nirgends an.
   Die empfangende NAS installiert mit ihrer eigenen DSM-Aufgabe oder ihrem
   eigenen Konto, erzwungene 2-Faktor-Anmeldung spielt keine Rolle.
2. **Schutz von Ende zu Ende.** Jedes Zertifikat reist von der Quell-NAS
   signiert und für die empfangende NAS verschlüsselt (CMS, `openssl cms`).
   Nur die empfangende NAS kann es lesen, und sie nimmt nur an, was die
   gekoppelte Quell-NAS signiert hat. HTTPS wird zusätzlich genutzt, aber
   nicht vorausgesetzt: Die Quell-NAS hat vielleicht ein selbstsigniertes
   Zertifikat oder gerade das, das ersetzt wird.
3. **Der Administrator der Quell-NAS entscheidet**, welche Zertifikate eine
   empfangende NAS bekommt, und kann das jederzeit zurücknehmen.
4. **Eine kompromittierte Quelle übernimmt nicht die empfangende NAS.** Sie
   kann nur Zertifikate unter den vereinbarten Namen liefern, und die
   empfangende NAS prüft: Schlüssel passt zum Zertifikat, Zertifikat gilt für
   diese Domain, nie ein älteres, nie über ein Zertifikat, das die empfangende
   NAS selbst bezieht.

## Koppeln (einmalig)

1. Quell-NAS: *Einstellungen > Andere NAS > Zertifikate an eine andere NAS
   weitergeben*. Zertifikate wählen, *Kopplungscode erstellen*. Advanced ACME
   zeigt die Adressen dieser NAS und einen Einmal-Code (16 Zeichen aus einem
   Alphabet von 32, 80 Bit, 30 Minuten gültig).
2. Empfangende NAS: *Einstellungen > Andere NAS > Zertifikate von einer
   anderen NAS übernehmen*. Adresse und Code eingeben, *Verbinden*.
3. Jede NAS hat einen eigenen Schlüssel (RSA 3072 mit selbstsigniertem
   Zertifikat, beim ersten Gebrauch erzeugt, `var/peer/id.key`). Die
   empfangende NAS schickt ihr Zertifikat mit `HMAC(Code, "pair1|" Zert)`.
   Die Quell-NAS prüft das, speichert das Zertifikat, macht den Code ungültig
   und antwortet mit ihrem eigenen Zertifikat, den vereinbarten
   Zertifikats-IDs und `HMAC(Code, "pair2|" ihr Zert "|" Zert der Empfängerin
   "|" IDs)`. Beide kennen nun den Schlüssel der anderen, die empfangende NAS
   weiß, welche Zertifikate sie von dieser Quelle je übernehmen darf, und der
   Code ist verbraucht.

## Abholen

- Die empfangende NAS holt zweimal täglich mit ihrer Erneuerungsprüfung ab,
  direkt nach dem Koppeln und bei *Jetzt abholen*.
- Anfrage: `peer`, `time` und eine Signatur von `fetch1|peer|time` mit ihrem
  Schlüssel. Die Quell-NAS antwortet nur bekannten Schlüsseln und nur
  innerhalb von fünf Minuten um die signierte Zeit.
- Antwort: je erlaubtem Zertifikat eine CMS-Nachricht, von der Quell-NAS
  signiert, dann für die empfangende NAS verschlüsselt. Darin: Format,
  Kennung der Empfängerin, Zeit, Zertifikats-ID, Schlüssel, Zertifikat, Kette.
- Die empfangende NAS entschlüsselt, prüft den Absender gegen den gekoppelten
  Schlüssel und die Punkte aus Grundsatz 4, legt das Zertifikat dort ab, wo
  acme.sh seine eigenen hat (`Le_Webroot='aacme_peer'`, `Le_NextRenewTime` im
  Jahr 2100, acme.sh erneuert es also nie) und installiert es in DSM wie ein
  eigenes. Eine fehlgeschlagene Installation wird beim nächsten Abholen
  wiederholt.

## Endpunkt

`ui/peer.cgi`, neben `api.cgi`. DSM liefert ihn ohne Anmeldung aus, deshalb:

- antwortet er erst, nachdem diese NAS mindestens einmal einen Kopplungscode
  erstellt hat,
- nimmt er nur GET an (DSM lehnt POST an Paket-CGIs ohne Anmeldung ab),
  höchstens 16 KiB, feste Felder mit strengen Formaten; in der Anfrage steht
  nichts Geheimes (Zertifikate, HMAC, Signatur),
- tut er nichts, bevor HMAC (Koppeln) oder Signatur (Abholen) geprüft sind,
- beantwortet er jeden Fehler gleich (403),
- verschickt er Zertifikate nur verschlüsselt für die anfragende NAS.

## Oberfläche

- Quell-NAS: Liste der NAS, die übernehmen dürfen (Name, Zertifikate,
  letzter Abruf), *Entfernen*; Kopplungscode für ausgewählte Zertifikate.
- Empfangende NAS: Liste der Quellen (Adresse, letzter Abruf, Ergebnis),
  *Jetzt abholen*, *Entfernen*. Übernommene Zertifikate erscheinen in der
  Übersicht als „Von einer anderen NAS“; aus *Jetzt erneuern* wird *Jetzt
  abholen*. Ein übernommenes Zertifikat, das auf der empfangenden NAS entfernt
  wird, wird nicht erneut übernommen.
- Einträge im Verlauf auf beiden Seiten.

## Nicht in der Testversion

- Eine Warnung, wenn die Quelle vor Ablauf nichts mehr liefert (die
  empfangende NAS zeigt das Ergebnis des letzten Abrufs).
- Übernehmen auf eine NAS ohne Advanced ACME (DSM 6, andere Geräte).
- Texte in anderen Sprachen als Englisch und Deutsch (sie zeigen Englisch).

## Risiken

- Wer den Paketordner der Quell-NAS liest, hat die Zertifikatsschlüssel
  ohnehin; die Funktion schafft keinen neuen Weg dorthin.
- `peer.cgi` ist neue Angriffsfläche auf der Quell-NAS. Er antwortet nur
  gekoppelten Schlüsseln und nur mit verschlüsselten Daten; der Kopplungscode
  ist kurzlebig und nur einmal gültig.
- Eine verlorene empfangende NAS bekommt weiter Zertifikate, bis sie auf der
  Quell-NAS entfernt wird.
- Vor dem Schlüsseltausch ist der Kopplungscode das einzige Geheimnis: Wer
  ihn in seinen 30 Minuten sieht und schneller ist, kann statt der gewünschten
  NAS koppeln. Die Quell-NAS zeigt jede gekoppelte NAS, sie lässt sich
  entfernen.
