# Security incident: the Android signing key was in the public repo

Status: fixed on the tip of `main` on 2026-12-10, and on `plan/reshape` since
2026-12-09. History is **not** rewritten: the keystore stays in the history of
`main` and of the other branches. Read "What is still exposed" first.

## The new key (in use since 2026-12-15)

The key that signed every build up to and including `v1.0.1` is public and
**dead**. Nothing signs with it again.

Builds from 2026-12-15 on use a new key. Nothing of it is in this repository:
the keystore and its passwords live only in the four GitHub Actions secrets
`ANDROID_KEYSTORE_BASE64`, `ANDROID_KEYSTORE_PASSWORD`, `ANDROID_KEY_ALIAS` and
`ANDROID_KEY_PASSWORD`, and the Android job writes `android/key.properties` on
the runner only.

- Type: RSA 4096, PKCS#12, alias `nexus`, made 2026-12-15, valid to 2054-05-02.
- Subject: `C=FR, ST=Ile-de-France, L=Paris, O=Nexus, OU=Mesh, CN=Nexus`.
- SHA-256 fingerprint:
  `B1:DC:0B:1B:B5:D2:55:FE:B4:E2:FA:A8:81:41:D0:57:4D:26:B1:8C:17:08:E7:B6:1E:64:9C:E6:D9:DA:68:81`

Android refuses an update whose signing certificate differs, so installing a
build signed with the new key over one signed with the old key **needs one
uninstall first**, and the uninstall erases the app's settings and mesh
identity. After that, every later build signed with the new key installs over
the previous one and keeps the data. A build signed with the old key still
installs over an existing old-key app (and keeps its data), but it is the key
that is burned, so it is not the one to publish.

## What was exposed

| File | What was in it | Added | Removed from the branch | How long public |
| --- | --- | --- | --- | --- |
| `android/app/nexus-release.jks` | The Android release keystore (2,726 bytes, JKS, alias `nexus`) | `3b32594`, 2026-08-23 | `2493acd`, 2026-12-09 | about 108 days |
| `android/app/build.gradle.kts` | `storePassword = "***"`, `keyPassword = "***"`, `keyAlias = "nexus"`, `storeFile = "nexus-release.jks"` in plain text (lines 38–41 at `3b32594`) | `3b32594`, 2026-08-23 | `2493acd`, 2026-12-09 | about 108 days |

Both files were in a **public** repository (`github.com/TVcraft01/nexus`). A
keystore plus its store password is everything needed to sign an APK that
Android accepts as an update to Nexus. The key and the passwords in this report
are masked as `***` on purpose: they are already public in the git history, and
repeating them makes it worse, not better.

No other secret was found. The search covered the working tree and the history
of every branch:

- file names: `*.jks`, `*.keystore`, `key.properties`, `keystore.properties`,
  `*.keystore.properties`, `local.properties`, `*.env`, `*.p12`,
  `*.mobileprovision` — only the keystore above matched;
- content: `storePassword`, `keyPassword`, `AIza…` (Google API keys), `ghp_` and
  `github_pat_` (GitHub tokens), `xox…` (Slack), `sk-…` (OpenAI-style),
  `AKIA…` (AWS), private-key blocks, JWTs — no match in any commit;
- `android/gradle.properties` was checked line by line and holds Gradle flags
  only, no password, on `main` and on `plan/reshape`.

## The key is burned

Assume someone has a copy. It has been downloadable without a login for months,
forks keep it after a delete, and search engines and archive services have it.
Deleting the file does not fix that. **Do not sign anything with it again.**
A new key is the only fix.

## What is still exposed

The file is gone from the tip of `main` as of commit `74b61eb` (2026-12-10), and
from the tip of `plan/reshape` (which removed it on 2026-12-09, commit
`2493acd`). It is **still in the history**: every
commit between `3b32594` and the removal commit holds the keystore, and about 70
branches that were created before the removal still carry it at their tip.
Anyone can still read `android/app/nexus-release.jks` from any of those
branches or from any old commit, and anyone who forked or cloned the repo keeps
a copy. That copy stays until a history rewrite is decided (see the end of this
page).

The urgent step that needs no history rewrite: make the new key, use it from
now on, and stop publishing builds signed with the old one. After that the old
key cannot be used against future installs — Android refuses an update whose
signature differs, so a new key means the old one can no longer impersonate a
newer version.

## Rotation: make a new key (the owner runs this, in his own terminal)

The key described above was made for CI on 2026-12-15 and its private half
exists only as a GitHub Actions secret; the person who set it did not keep a
copy, so it must be replaced from the owner's own machine if it is ever lost.
The steps below make a key on his own machine. The passwords are typed at the
prompt, **never** as arguments, so they do not land in shell history, in `ps`,
or in a log.

1. Make the folder that will hold the key, outside the repository:

   ```bash
   mkdir -p ~/nexus-signing && chmod 700 ~/nexus-signing
   ```

2. Make the key. This is the one command:

   ```bash
   keytool -genkeypair -v -keystore ~/nexus-signing/nexus-release.jks -storetype JKS -alias nexus -keyalg RSA -keysize 2048 -validity 10000
   ```

   `keytool` asks for a keystore password (twice), then the key password (press
   Enter to use the same one), then a name, organization and city that can be
   anything. Type the passwords only at those prompts.

3. Point the build at it. Create `android/key.properties` **in his clone**,
   never committed (`*.jks`, `key.properties` and `local.properties` are in
   `.gitignore`, and `.github/scripts/check-secrets.sh` fails if one is ever
   tracked):

   ```properties
   storeFile=/home/OWNER/nexus-signing/nexus-release.jks
   storePassword=***
   keyAlias=nexus
   keyPassword=***
   ```

   `storeFile` is an absolute path here on purpose: the key lives outside the
   repository, so a relative path would break. In CI put the keystore in a
   secret (base64 of the file) and write it to a path before
   `flutter build apk --release`.

4. Keep two offline copies of `nexus-release.jks` and its password (for
   example an encrypted archive on two separate disks, or a password manager
   entry plus a printed copy in a safe). Losing them means no update can ever
   be installed over the current app.

5. Check the key it produced:

   ```bash
   keytool -list -v -keystore ~/nexus-signing/nexus-release.jks -alias nexus
   ```

   It asks for the password and prints the SHA-256 fingerprint. Keep that line:
   it is how a build is checked against the key later.

6. Uninstall the app on any phone that has a build signed with the old key.
   Android will not install an update over an app whose signature changed.

## If Nexus is published on a store

Google Play ties an app to its signing identity, so a new key cannot simply
replace the old one:

- **Play App Signing is on (the default for new apps):** the key on the phone
  is not the one Play uses. The key above becomes the **upload key**. To replace
  it, use the Play Console: the app → *Test and release* → *App signing* →
  *Request key reset* (or *Upload key reset*). Google checks the request; a new
  upload key must then be registered with the same procedure.
- **Play App Signing is off:** the app's identity is the key itself. A key
  reset is only possible through Play Console support, for the same reason:
  the old package cannot be updated by a different key.
- **Other stores (F-Droid, Aptoide, Samsung):** each has its own reset process.
  Ask the store before publishing a build with a new key.

## Why history was not rewritten -- what cleaning it would cost

Removing a file from every commit means new commit hashes for every branch that
ever held it (about 70 here), so every clone, fork and open pull request breaks
and has to be re-cloned, every tag has to be moved or dropped, every CI run that
pins a commit by hash stops matching, and GitHub keeps the old objects reachable
through pull-request refs and caches until support purges them. Rewriting also
needs a force-push to every branch, which is the one operation that can lose
other people's work. Because the key is dead as soon as a new one is used, the
cleanup buys little security and costs a day of coordination: that is why it is
a separate decision, for the owner, with a backup taken first. If he wants it,
the narrow version is to rewrite only the branches that still have the file at
their tip, and to leave closed pull requests alone.

## What stops the next one

- `.gitignore`: `*.jks`, `*.keystore`, `*.p12`, `*.pfx`, `*.mobileprovision`,
  `key.properties`, `keystore.properties`, `*.keystore.properties`,
  `local.properties`, `.env`, `*.env`.
- `.github/scripts/check-secrets.sh`: fails when a tracked file is a key file,
  or holds a private key, a password assigned to a quoted string, a known token
  prefix, or a long random token.
- `.githooks/pre-commit`: runs that script before a commit. Enable it once with
  `git config core.hooksPath .githooks`.
- `.github/workflows/build.yml`, job `secrets` on `plan/reshape`: runs the same
  script on every push and pull request, before the build jobs. That one-job
  change has not reached `main` yet: a GitHub token without the `workflow` scope
  cannot write that file, so it lands when a token with that scope pushes it.
  Until then the pre-commit hook is the only automatic check.
