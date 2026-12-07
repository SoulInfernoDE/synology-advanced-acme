<h1 align="center">Advanced ACME for Synology DSM</h1>

<p align="center">
  <img src="assets/icon.svg" width="128" alt="Advanced ACME logo">
</p>

<p align="center">
  <a href="README.de.md">Deutsche Version</a>
</p>

Automatic SSL certificates for Synology DSM 7 and DSM 6.2.4 from **IONOS SSL**, Let's Encrypt, ZeroSSL or any other ACME server, set up with a guided assistant and renewed automatically.

Since 10 March 2026, IONOS issues SSL certificates with a technical validity of **180 days** instead of one year. A certificate installed by hand would have to be replaced twice a year. The IONOS ACME server needs *External Account Binding* (EAB), which the DSM certificate dialog does not support. Advanced ACME closes that gap.

![Certificate overview](docs/screenshots/certs-en.png)

## Features

- **Guided assistant for non-technical users**, with IONOS first. It explains step by step where to find the EAB data (Key ID and HMAC key) and the IONOS DNS API key, checks each entry immediately and lists the domains of your IONOS account to choose from.
- **DNS validation (DNS-01)**: the NAS does not need to be reachable from the internet, and no ports are opened. Supports IONOS and every other DNS provider supported by acme.sh (200+). Forms for those providers are generated from the acme.sh plugins.
- **DNS alias for domains without a DNS API** (optional, in the DNS step of the assistant): the validation runs in an alias domain at a provider with an API, for example IONOS, while the domain itself stays where it is. The assistant shows the CNAME record each domain needs once (`_acme-challenge.your-domain` → `_acme-challenge.alias-domain`) and checks it before requesting the certificate. Renewals use the alias automatically. This also limits the DNS API key to the alias zone.
- **Networks that block public DNS servers** (for example with Pi-hole or a firewall rule): acme.sh checks over DNS-over-HTTPS whether the TXT record is publicly visible. If the NAS cannot reach such a service, Advanced ACME says so while the job is still running. Optionally, in the DNS step of the assistant, a fixed waiting time replaces this check, also for slow DNS providers.
- **Several certificates in one run** (optional): in the domains step, *+ Another certificate* adds addresses that get a certificate of their own, for example one per domain. A pasted list with blank lines can be split into one certificate per block. The certificates are requested one after another and installed in DSM separately; *Try again* repeats only the ones that failed.
- **Native DSM integration**: certificates are installed through the official DSM Web API into *Control Panel > Security > Certificate*. You can add a new certificate or replace an existing one. Service assignments, such as the DSM desktop or reverse proxy, stay in place after every renewal.
- **Automatic renewal** by a package service, twice a day, by default 30 days before expiry. The service supports ACME Renewal Information (ARI), so the CA can request an earlier renewal.
- **2-step verification**: the code is needed once, after which the NAS is a trusted device.
- **Expert mode**: an acme.sh console in the browser and an `advanced-acme` command for SSH. Certificates created there also appear in the overview and are renewed automatically.
- **acme.sh updates (optional, experimental)**: newer official acme.sh releases can be installed from *Settings*, manually or automatically. Only releases signed by the author of acme.sh are installed. The bundled version stays in place, and you can return to it with one click. Advanced ACME is tested with the bundled version only.
- **All 20 DSM languages**: English, German, French, Italian, Spanish, Dutch, Polish, Portuguese, Russian, Swedish, Danish, Norwegian, Czech, Turkish, Hungarian, Thai, Japanese, Korean, Simplified and Traditional Chinese. The app follows the DSM language, or the browser language outside DSM.
- **Light or dark**: follows the light or dark mode of the operating system by default; under *Settings > Appearance* always light like DSM or always the own dark design (DSM 7 has no dark mode of its own).

| Assistant: provider | Assistant: IONOS account | Expert mode |
|---|---|---|
| ![](docs/screenshots/new-en.png) | ![](docs/screenshots/new-ionos-en.png) | ![](docs/screenshots/expert-en.png) |

## Why a package, and not a patch of the DSM certificate dialog?

The DSM certificate dialog is part of the operating system, under `/usr/syno`. Any change there is overwritten by the next DSM update. It can also make the update fail or leave DSM in an inconsistent state. Advanced ACME therefore keeps strictly to supported interfaces:

| | Advanced ACME |
|---|---|
| System files | none modified |
| Root rights | not needed: runs as its own package user (DSM 7 standard) |
| Cron jobs | none, so the DSM Security Advisor raises no warning. Renewals run in the package service |
| Data | `/var/packages/AdvancedACME/var`, survives DSM and package updates |
| Certificate installation | official DSM Web API, the same path as acme.sh's `synology_dsm` hook |
| acme.sh | the original, bundled as the official release 3.1.7 with one small adjustment (see below); newer releases can be installed optionally |

## Installation

1. Download the package from the releases, or build it yourself (see below):
   - DSM 7: `AdvancedACME-<version>-noarch.spk`
   - DSM 6.2.4: `AdvancedACME-<version>-dsm6-noarch.spk`
2. In DSM, open **Package Center > Manual Install** and select the file. DSM warns that the package is not signed by Synology, which is normal for third-party packages. DSM 6 installs only packages signed by Synology by default; the DSM 6 package is signed by Advanced ACME, see below.
3. Open **Advanced ACME** from the main menu and follow the assistant.

Requirements: DSM 7.0 or newer, or DSM 6.2.4; any CPU architecture (`noarch`).

**DSM 6: trust the publisher once.** In **Package Center > Settings > Certificate**, import [`docs/signing-key.asc`](docs/signing-key.asc) (also attached to every release; fingerprint `4949 D56C 8373 7011 18C0  5DB4 13EA 0DE9 2E4E 9DC2`), then set **Package Center > Settings > General > Trust Level** to *Synology Inc. and trusted publishers*. DSM 6 then installs the package and checks its signature (timestamped by Synology). Without importing the certificate, the trust level *Any publisher* works as well.

DSM 6 and DSM 7 each refuse the other's package, so the same contents ship as two files. On DSM 6, certificates are RSA only, because DSM 6 cannot install ECDSA certificates, and acme.sh is updated with the package only (checking the signature of newer acme.sh releases needs Python 3, which DSM 6 does not have).

### What you need for IONOS

- An IONOS contract with a free **DV certificate** slot. OV and EV certificates cannot be issued via ACME.
- The domain must use the **IONOS name servers**.
- **EAB data**: in your IONOS account, open *SSL certificates*, then *ACME External Account Bindings* ([direct link](https://ssl.ionos.com/certificates/acme-accounts)), then *Create account*. You get a Key ID and an HMAC key. The HMAC key is shown only once.
- **An existing IONOS certificate set up by hand** must be linked to ACME once: on the IONOS page *SSL certificates*, choose *Manage* for the certificate, then *Advanced settings* > *Migrate to ACME*, and select the External Account Binding. Otherwise IONOS answers the request with “No available certificate found for the requested domain(s)”.
- **IONOS API key** for the DNS entries: create it in the [IONOS developer portal](https://developer.hosting.ionos.com/docs/getstarted). It consists of a public prefix and a secret.
- **A DSM administrator sign-in, once.** By default the assistant uses it to create the DSM task (see below), so no account is stored. Under *More options* it can create its own account `advanced-acme` instead (member of `administrators`, long random password) and store only that account, or experts can enter an existing one. As long as none of these is set up, the assistant starts with this step. DSM policies for new accounts are handled: if DSM requires a password change at the first sign-in, the account sets another random password itself.
- **The DSM task** (default). Advanced ACME creates the task “Advanced ACME” in the DSM Task Scheduler. It also works when DSM requires 2-step verification for all administrators, where no account of its own can sign in. It is a triggered task: DSM starts it at boot, and it waits in the background as root. It installs renewed certificates locally with DSM's own `synowebapi`, the way DSM installs its Let's Encrypt certificates. While there is nothing to do it only reads the package folder from the cache and writes to RAM, so the disks can go to sleep. No DSM account or password is stored. (Up to version 0.1.11 the task ran every minute; DSM records each run on the system partition, which kept the disks awake. *Update task* in the settings switches to the new task.) The error message also explains the alternative: exempt the account by choosing “Custom” 2-step verification enforcement with individually selected administrators.

## Security

- Only DSM administrators can open the application. The backend checks the DSM session and membership in the `administrators` group on every request. Requests need DSM's SynoToken (when DSM's CSRF protection is on, the default) and a custom header, which protects against CSRF.
- Access data (DNS API key, DSM account, EAB data) are stored in the package's data folder. The folder has mode `700` and its files `600`, so only the package user can read them. The DSM password is stored once, in `secrets/dsm.conf`, and is not copied into every acme.sh domain configuration.
- The account `advanced-acme` is created through the DSM Web API, without root rights. DSM refuses user management over the loopback address, so these calls use the NAS's own network address; certificates are installed over `localhost` as before. *Remove account* in the settings, switching to another account, or uninstalling with *delete data* deletes it from DSM again.
- The DSM task's script is stored in the task itself (root-owned). It never runs files of the package, only reads the certificates handed over, validates them, and writes its results to `/run/advanced-acme`, which belongs to root. It deletes itself when you remove it in Advanced ACME or uninstall the package.
- Every step of this kind (account created or deleted, task created, certificate installed by the task, task removed) is listed under *Settings > History*.
- Advanced ACME passes secrets to background jobs and to curl through the environment and standard input, never on the command line. Two exceptions come from acme.sh: the EAB values of the one-time `--register-account` call, and, only when a DSM account is used instead of the DSM task, the sign-in of its `synology_dsm` hook.
- DSM certificate checks are skipped only for this NAS itself; a different host in the DSM connection settings gets the password over verified HTTPS only (unless you choose HTTP yourself).
- DNS plugin variables are allowlisted per plugin, so the browser cannot set variables such as `PATH`. The expert console runs calls made only of well-known options right away ([src/lib/expert.sh](src/lib/expert.sh)). Everything else, for example hooks and `--reloadcmd`, needs the DSM password (and 2-step verification code) of the signed-in administrator for that one call; it is checked by DSM and not stored. Options that would move or update acme.sh (`--home`, `--upgrade`, `--install` and others) are always blocked.

## acme.sh updates

The package ships the acme.sh release it was tested with (currently 3.1.7). Under *Settings > acme.sh version*, you can check for newer official releases, install one, or let the renewal service install new releases automatically, at the earliest 7 days after it first saw them. These versions are **experimental with Advanced ACME**, and the interface shows a warning while one is active.

- The update is downloaded from the official acme.sh releases on GitHub and installed in the data folder (`var/acme-sh`). The bundled copy is never modified.
- **Signature check.** The package contains no checksums. The NAS verifies the release itself ([src/lib/acmeverify.py](src/lib/acmeverify.py)): the release tag must be signed with the SSH key of the acme.sh author ([src/share/acme.sh.signers](src/share/acme.sh.signers)), and the content of every file in the archive must match the commit that tag names. Nothing from the archive is executed before that, and on any difference nothing is installed. Releases without a signed tag (before 3.1.6) are refused.
- One small adjustment is applied to the bundled acme.sh and to every update ([src/lib/acmepatch.sh](src/lib/acmepatch.sh)): after the order is finalized, acme.sh only polled 30 times, 2 seconds apart, for the certificate. The IONOS ACME server often needs several minutes, so acme.sh gave up although IONOS issued the certificate. With the adjustment it polls with increasing pauses (2, 5, 10, then 20 seconds) for about 9 minutes. If a later acme.sh release changes this code, the adjustment is skipped.
- An update is refused if the archive does not contain the expected version, if the Synology hook or the IONOS plugin is missing, or if a DNS plugin used by one of your certificates was removed.
- *Return to bundled version* deletes the updated copy. Certificates and settings are not affected.
- If a later package update ships a newer acme.sh than the installed update, the bundled version is used again automatically.

## Command line (SSH)

```bash
sudo advanced-acme acme --list
```

```bash
sudo advanced-acme acme --renew -d nas.example.com --force
```

```bash
sudo advanced-acme cron
```

```bash
sudo advanced-acme acme-update
```

`advanced-acme` switches to the package user automatically, so file ownership stays correct. To install a certificate into DSM, use the deploy hook `advanced_acme_dsm`. It uses the DSM account from the settings and calls acme.sh's original `synology_dsm` hook.

## Languages

All texts come from locale catalogs, with English as the base and fallback language:

- `src/ui/i18n/<language>.json`: the web interface (BCP 47 codes such as `fr`, `pt-BR`, `zh-TW`)
- `src/ui/texts/<DSM code>/strings`: main menu entry and DSM notifications (DSM codes such as `fre`, `ptb`, `cht`)
- `package/descriptions/<DSM code>.txt`: description in Package Center

The language is taken from the DSM session; outside DSM, from the browser. It can also be set under *Settings > Language*. Apart from English and German, the translations have not yet been reviewed by native speakers, so corrections are welcome. The wizard links to the IONOS site of the user's country where one exists (ionos.de, .fr, .es, .it), otherwise to ionos.com. `python3 tests/check-i18n.py` reports missing, extra or inconsistent texts in every language. To add a language, add the three files above and map its DSM code in `DSM_LANGS` in `src/ui/app.js`.

The acme.sh logs under *Show technical details* stay in English.

## Project layout

```
src/bin/advanced-acme            CLI and renewal service
src/lib/*.sh                     backend (bash 4.3 or newer: DSM 6.2 ships 4.3, DSM 7 4.4)
src/ui/                          web interface, CGI API, DSM app integration, locale catalogs
src/acme-hooks/deploy/           advanced_acme_dsm deploy hook
package/                         SPK control files and Package Center descriptions (INFO is generated by build.sh)
vendor/acme.sh/                  official acme.sh release (GPL-3.0), see tools/update-vendor.sh
tests/                           end-to-end test with Pebble and a DSM/IONOS mock
tools/                           build helpers
```

## Building

```bash
./build.sh
```

The results are `dist/AdvancedACME-<version>-noarch.spk` (DSM 7) and `dist/AdvancedACME-<version>-dsm6-noarch.spk` (DSM 6.2.4), with the same contents. With `SIGN_KEY=<fingerprint>` (and `GNUPGHOME` pointing to the key), build.sh signs the DSM 6 package with `tools/sign-spk.py`, the way Synology's package signing works: a detached GPG signature over the package files, timestamped by Synology's timestamp server. It needs bash, tar and python3. The version is set in `VERSION`.

Other packaging systems can take only the package contents: `./build.sh --stage DIR` writes the files of `package.tgz` to `DIR` and uses an acme.sh that is already in `DIR/acme.sh` instead of `vendor/acme.sh`. With `ACME_UPDATES=0` the build leaves out the optional acme.sh updates from the interface; acme.sh is then updated only with the package. Advanced ACME finds its package name and package user at runtime, so the package may be named differently (for example `advanced-acme` with the user `sc-advanced-acme`).

## Tests

The end-to-end test runs the complete flow through the CGI API against [Pebble](https://github.com/letsencrypt/pebble). Pebble is set up like the IONOS ACME server: External Account Binding required, 180-day certificates. A mock of the DSM Web API (login, 2-step verification, certificate list and import, user management) and of the IONOS DNS API stands in for the NAS. The test covers registration with EAB, a wildcard certificate via DNS-01, installation in DSM, replacing the DSM default certificate, 2FA device tokens, renewal, ECDSA, the expert console, the service and input validation.

```bash
go install github.com/letsencrypt/pebble/v2/cmd/pebble@latest github.com/letsencrypt/pebble/v2/cmd/pebble-challtestsrv@latest
```

```bash
tests/e2e.sh
```

```bash
python3 tests/check-i18n.py
```

`tests/dev-env.sh` starts the same environment with the web interface at `http://127.0.0.1:8099/index.html`, for working on the UI.

## Status and limitations

- **Beta.** Tested on a real DiskStation with the current DSM version: a certificate was issued by the live IONOS ACME server and installed in DSM. Also tested end to end against Pebble and a DSM Web API mock, and on Virtual DSM 7.2.2: installation, the app in the DSM main menu, sign-in through the DSM session, issuing and installing a certificate, replacing the DSM default certificate, creating and deleting the DSM service account, the DSM task with 2-step verification enforced for all administrators (including replacing the default certificate and self-deletion on uninstall), renewal service, upgrade and uninstallation.
- IONOS documents its ACME server with Certbot and win-acme. Advanced ACME uses DNS-01 through the IONOS DNS API, which requires the IONOS name servers, as IONOS does anyway.
- Removing a certificate from Advanced ACME leaves it in DSM. Delete it there if you no longer need it.
- When uninstalling, a dialog asks whether to delete the stored access data and acme.sh data (preselected). Deleting them also deletes the DSM account `advanced-acme` if Advanced ACME created it. If you keep them, a reinstallation continues with them. Certificates installed in DSM remain either way, but are no longer renewed.

## SynoCommunity

Publishing in the [SynoCommunity](https://synocommunity.com) repository is planned once the package has been tested on real DiskStations. SynoCommunity builds all packages with its [spksrc](https://github.com/SynoCommunity/spksrc) framework, so the package will have to be ported to an spksrc `spk/` Makefile (noarch, `SERVICE_USER = auto`, DSM UI). Merging also requires a tested new installation and upgrade.

## License

GPL-3.0, see [LICENSE](LICENSE). Includes [acme.sh](https://github.com/acmesh-official/acme.sh) (GPL-3.0).

Synology and DSM are trademarks of Synology Inc. IONOS is a trademark of IONOS SE. This project is not affiliated with either company.
