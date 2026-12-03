# Draft: certificates from another NAS

Status: draft, test builds only. [Deutsche Version](peer-import.de.md)

## Goal

A NAS with Advanced ACME (the *receiving NAS*) takes over certificates that
Advanced ACME on another NAS (the *source NAS*) obtains, and installs them in
its own DSM. Renewals arrive by themselves.

Useful when:

- the certificate provider allows only one certificate (for example one
  wildcard slot in an IONOS contract),
- the DNS API key should be stored on one NAS only,
- several devices need exactly the same certificate.

Where every NAS can get its own certificate (Let's Encrypt, ZeroSSL), that
remains the simpler way.

## Why not acme.sh's synology_dsm hook to the other NAS?

acme.sh can deploy to another DiskStation (`SYNO_HOSTNAME`). For that it
stores the user name and password of an administrator of the other NAS on the
source (base64, readable like plain text), and with enforced 2-step
verification also a device token or the TOTP secret, which puts both factors
in one file. DSM has no role that may only install certificates, so whoever
reads that file controls the other NAS. The default `SYNO_SCHEME` is `http`.

This draft does it the other way round: no credentials of another device are
stored anywhere.

## Principles

1. **The receiving NAS fetches.** The source NAS never signs in anywhere. The
   receiving NAS installs with its own DSM task or account, so enforced 2-step
   verification does not matter.
2. **End-to-end protection.** Each certificate travels signed by the source
   NAS and encrypted for the receiving NAS (CMS, `openssl cms`). Only the
   receiving NAS can read it, and it accepts only what the paired source NAS
   signed. HTTPS is used as well, but not relied upon: the source NAS may have
   a self-signed certificate, or the very one being replaced.
3. **The administrator of the source NAS decides** which certificates a
   receiving NAS gets, and can revoke that at any time.
4. **A compromised source cannot take over the receiving NAS.** It can only
   deliver certificates under the agreed names, which the receiving NAS
   checks (key matches certificate, certificate is for that domain, never an
   older one, never over a certificate the receiving NAS obtains itself).

## Pairing (once)

1. Source NAS: *Settings > Other NAS > Let another NAS take over
   certificates*. Pick the certificates, *Create pairing code*. Advanced ACME
   shows the addresses of this NAS and a one-time code (16 characters from an
   alphabet of 32, 80 bits, valid 30 minutes).
2. Receiving NAS: *Settings > Other NAS > Take over certificates from another
   NAS*. Enter address and code, *Connect*.
3. Each NAS has its own key (RSA 3072 with a self-signed certificate, created
   on first use, `var/peer/id.key`). The receiving NAS sends its certificate
   with `HMAC(code, "pair1|" cert)`. The source NAS checks it, stores the
   certificate, invalidates the code and answers with its own certificate,
   the agreed certificate ids and `HMAC(code, "pair2|" its cert "|"
   receiver's cert "|" ids)`. Both now know each other's key, the receiving
   NAS knows which certificates it may ever take over from this source, and
   the code is used up.

## Fetching

- The receiving NAS fetches twice a day with its renewal check, right after
  pairing and on *Fetch now*.
- Request: `peer`, `time` and a signature of `fetch1|peer|time` with its key.
  The source NAS answers only to known keys and only within five minutes of
  the signed time.
- Answer: one CMS message per allowed certificate, signed by the source NAS,
  then encrypted for the receiving NAS. Inside: format, receiver id, time,
  certificate id, key, certificate, chain.
- The receiving NAS decrypts, checks the signer against the paired key and
  the checks listed under principle 4, stores the certificate where acme.sh
  keeps its own (`Le_Webroot='aacme_peer'`, `Le_NextRenewTime` in 2100, so
  acme.sh never renews it) and installs it in DSM like an own certificate. A
  failed installation is repeated at the next fetch.

## Endpoint

`ui/peer.cgi`, next to `api.cgi`. DSM serves it without a sign-in, so it:

- answers only after this NAS created a pairing code at least once,
- accepts GET only (DSM refuses POST to package CGIs without a sign-in), at
  most 16 KiB, fixed fields with strict formats; nothing secret is in the
  query (certificates, HMAC, signature),
- does nothing before the HMAC (pairing) or signature (fetch) is verified,
- answers every failure the same way (403),
- sends certificates only encrypted for the asking NAS.

## Interface

- Source NAS: list of NAS that may take over (name, certificates, last
  fetch), *Remove*; pairing code for selected certificates.
- Receiving NAS: list of sources (address, last fetch, result), *Fetch now*,
  *Remove*. Taken-over certificates appear in the overview as "From another
  NAS"; *Renew now* becomes *Fetch now*. A taken-over certificate removed on
  the receiving NAS is not taken over again.
- History entries on both sides.

## Not in the test build

- A warning when the source stops delivering before expiry (the receiving
  NAS shows the result of the last fetch).
- Taking over to a NAS without Advanced ACME (DSM 6, other devices).
- Texts in languages other than English and German (they show English).

## Risks

- Whoever reads the package folder of the source NAS has the certificate keys
  anyway; the feature adds no new way to get them.
- `peer.cgi` is new attack surface on the source NAS. It only answers to
  paired keys and only with encrypted data; the pairing code is short-lived
  and single-use.
- A lost receiving NAS keeps getting certificates until it is removed on the
  source NAS.
- The pairing code is the only secret before the keys are exchanged: whoever
  sees it within its 30 minutes and is faster can pair instead. The source
  NAS shows every paired NAS, which can be removed.
