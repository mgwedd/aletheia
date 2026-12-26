# Data safety: never lose the key, never corrupt the data

Two failure modes are catastrophic for a clinician and unacceptable for a
HIPAA-covered record: **losing access to their own data** (a key they can't
recover) and **corrupting their data** (a bad migration in an app update). Both
are worse than the threat encryption defends against, because both destroy the
record itself. This document is the model for avoiding each without a hostile UX.

It is an engineering design reference, not legal advice. It complements
[ENCRYPTION.md](ENCRYPTION.md) (the cipher details) and
[HIPAA-SAFEGUARDS.md](HIPAA-SAFEGUARDS.md) (the §164.312 mapping).

---

## Part 1 — Never lose the key (recoverability)

### The trap to avoid

A single passphrase that is the *only* way to decrypt is maximally secure and
maximally hostile: forget it once and years of clinical records are gone
forever, with no reset and no backdoor. HIPAA calls encryption *addressable*
precisely because unrecoverable ePHI is itself a availability failure
(§164.312(a)(2)(iv) sits next to the contingency-plan requirement
§164.308(a)(7)). The goal is **"encrypted to everyone but the clinician, and the
clinician has more than one way back in."**

### Model: one DEK, many independent unwrap paths (envelope encryption)

All PHI is sealed under one random 256-bit **Data Encryption Key (DEK)**. The
DEK is never stored in the clear; it is stored *wrapped* under one or more
**Key-Encryption Keys (KEKs)**, LUKS-keyslot style. **Any** slot can unwrap the
DEK, so losing one path never locks the clinician out — that is the whole
anti-hostility property.

```
                         ┌──────────────────────────────────────────┐
   PHI files ◀──seal──   │   DEK  (random 256-bit, never on disk raw) │
   (transcripts,         └──────────────────────────────────────────┘
    audio, DB, …)              ▲          ▲              ▲
                               │          │              │
                    unwrap ────┤          ├──── unwrap   ├──── unwrap
                               │          │              │
                    ┌──────────┴──┐  ┌────┴────────┐  ┌──┴───────────────┐
                    │ Device KEK  │  │ Recovery    │  │ Cloud escrow     │
                    │ (this Mac,  │  │ passphrase  │  │ (not offered)    │
                    │ Touch ID /  │  │ (password   │  │                  │
                    │ account)    │  │  manager)   │  │                  │
                    └─────────────┘  └─────────────┘  └──────────────────┘
                     default, silent   break-glass       trusted off-device
                     tied to macOS ID  human-held        recovery
```

Adding or removing a slot **never re-encrypts a single PHI file** — it only
wraps the same DEK another way. This is exactly the shape the keystore already
has: `Keystore.wrappings: [Wrapping]` with a `kind` per slot
(`Sources/App/Services/Crypto/Keystore.swift`).

### The three paths, and the tradeoffs

| Path | Unlocks when | Lost when | Tradeoff |
| --- | --- | --- | --- |
| **Device KEK** (default) | Every launch on this Mac, gated by the macOS account (and Touch ID where available) | The macOS account/keychain is erased or the clinician moves to a new Mac | Silent and not hostile, but device-bound — must be paired with an off-device path |
| **Recovery passphrase** | The clinician types it (new Mac, keychain reset, restore) | Forgotten *and* the device path is also gone | The break-glass path; low-entropy, so PBKDF2-600k + per-slot salt makes a stolen keystore expensive |
| **Cloud escrow** (not offered; design idea only) | Would restore on another Mac from a cloud copy of the wrapped key | n/a | Nothing is escrowed or uploaded today |

The clinician is locked out only if **every** path they enabled is lost at once.
With device + passphrase (the default after first-run), that means forgetting the
passphrase **and** losing the Mac account simultaneously. A cloud escrow path
is not offered, so keep the recovery key and passphrase safe.

### "Tied to their ID, recoverable via computer auth"

The Device KEK is the request "recoverable unless they fully reset the machine":

- Today: DEK held in the login keychain as a generic password that is never
  synced to iCloud Keychain, keyed by the keystore's random id
  (`Sources/App/Services/Crypto/DeviceKeyStore.swift`). The login password
  protects it, as it does the rest of the login keychain, and it goes where that
  keychain goes, including a system backup or a migration to a new Mac.
- **Hardening (planned):** wrap the keychain item in a `SecAccessControl` with
  `.biometryCurrentSet`/`.userPresence`, so reading the DEK requires a live
  Touch ID or the account password — presence-gated, and auto-invalidated if the
  enrolled biometrics change. This makes "your fingerprint is the key" literally
  true while keeping the passphrase as the portable fallback.
- **Promote the device path to a real keyslot.** Right now the device copy is a
  raw DEK stored beside the keystore rather than a `Wrapping`. Making it a
  first-class `kind: .deviceKey` slot means the keystore alone describes every
  way in, and the Secure Enclave can hold the wrapping KEK rather than the DEK
  itself.

### Non-hostile onboarding rules

1. **Passphrase first, device path opt-in.** In developer builds, first-run's encryption offer sets a passphrase
   *and* offers the device path ("Remember on this Mac", default off) — the
   passphrase is the only path unless the clinician opts in.
2. **Prove the passphrase is saved before it can matter.** Set-up asks the
   clinician to confirm that the recovery key is saved. Asking for the passphrase
   again later, to check it was recorded, is not built. Never let a *single*
   device-only path exist without a warning that a machine reset would lose
   everything.
3. **Make recovery legible.** Settings shows which paths are active ("This Mac ✓,
   Recovery passphrase ✓") so the clinician can see their safety net,
   add a path, or rotate the passphrase — all without re-encrypting data.
4. **Never a silent single point of failure.** Turning off the last off-device
   path is a deliberate, warned action (`Keystore.removingWrapping` already
   refuses to remove the last slot).

### HIPAA posture

- Keys never leave the Mac in usable form. A cloud escrow path is not built; if
  one ever is, it would upload only ciphertext. Transmission-security (§164.312(e)) holds.
- Multiple recovery paths satisfy the *availability* half of the encryption
  safeguard and support the contingency plan (§164.308(a)(7)) without weakening
  confidentiality — each path independently requires either this device's auth
  or a high-entropy-derived KEK.

---

## Part 2 — Never corrupt the data (safe, versioned updates)

### The trap to avoid

No amount of CI can prove an update's migration is correct against *this*
clinician's real data. A migration that runs in place and rewrites the only copy
turns a shipped bug into permanent, silent data loss. The rule: **an update may
never destroy the pre-update data until the clinician has seen the migrated data
and attested it is correct.**

### Model: version the data, snapshot before migrate, prune only on attestation

```
 app update ships new schema
        │
        ▼
 open data folder ──▶ SchemaMigrator.plan(current: user_version)
        │
        ├─ .upToDate            → nothing to do
        ├─ .needsNewerApp       → refuse to open; tell the clinician to update
        │                         (never downgrade-rewrite a newer file)
        └─ .migrate(steps,to)   → 1. SNAPSHOT current data  ──▶  .backups/migrations/<db>-pre-vN-<ts>
                                  2. apply steps in ONE transaction (all-or-nothing)
                                  3. stamp user_version = to
                                  4. keep the snapshot; DO NOT prune
                                            │
                                            ▼
                          next launch shows: "Updated your records to the new
                          format. Please check they look right."
                                     │                     │
                        "Everything looks good"      "Something's wrong"
                                     │                     │
                          prune snapshots older      Restore: close store,
                          than the last ATTESTED      copy .backups/migrations/…-pre-vN-…
                          version (keep ≥1 as          over live data, reopen
                          defense in depth)            at the prior version
```

### The pieces, and where they stand

| Piece | Status | Where |
| --- | --- | --- |
| **DB schema version** via `PRAGMA user_version` | **this PR** | `SQLitePersistenceCore` |
| **Ordered, transactional migration runner**; refuse-newer | **this PR** | `SchemaMigrator` (pure, unit-tested) + core |
| **File-format version** for the data folder | in place | `DataSchema` / `StoreMetadata` / `SchemaCompatibility` |
| **Snapshot-before-migrate** (DB via `VACUUM INTO`) — refuse to migrate if the pre-image can't be written | **in place** (dormant until a v2+ migration ships: v1 is the baseline, so no pre-image is taken today) | `MigrationBackup` (pure policy) + `SQLitePersistenceCore` |
| **Snapshot before an encryption on/off conversion** (rolling window of 5); on a successful *enable* the plaintext pre-image is deleted, on failure it is kept as the way back; after a *disable* a copy that opens without the key is added, since the older ones stay sealed | **in place** | `DatabaseSnapshotManager` + `DataMigrator` |
| **One backup home** (`.backups/`, a sub-folder per kind) and one-shot adoption of the older locations | **in place** | `BackupLayout` |
| **Local encrypted archive** (sealed with the user's key) | **in place, developer builds only**: Settings › Backups › Back Up Now needs at-rest encryption, so released builds do not offer it (user-chosen local folder; no schedule) | `LocalEncryptedBackupService`, `BackupCoordinator`, `EncryptedBackupArchive` |
| **Attest-then-prune** UX + **Restore previous version** | next | `MigrationBackup.prunable` ready; needs Settings + a post-update banner. Nothing prunes migration pre-images today. |
| **Snapshot the small JSON** (patient/session) alongside the DB | next | copy referenced JSON into the same pre-image set |
| **Whole-folder atomicity** across DB + files | partial | Back Up Now (developer builds) archives the whole folder (the database as a consistent snapshot, other files as they are at that moment) and Restore from backup recovers it into an empty folder |

### Where backups live (one layout)

Every local backup lives under one hidden folder in the data root,
`<dataRoot>/.backups/`, with a sub-folder per kind. `BackupLayout`
(`Sources/App/Services/BackupLayout.swift`) is the only place these paths are
defined; no other type hard-codes them.

```
<dataRoot>/
  .backups/
    migrations/   schema-migration pre-images    <db>-pre-v<N>-<UTC>.sqlite
                  kept until the clinician attests; never auto-pruned
    snapshots/    rolling DB snapshots           <UTC>-<reason>.sqlite
                  newest 5 kept (e.g. pre-encryption-change)
    archives/     encrypted archives  <UTC>-<reason>.aletheiabackup
                  newest 5 kept
```

- **Separate folders make retention safe.** The rolling-5 prune lists only
  `snapshots/`, so it can never delete an archive or a migration pre-image.
- **The data-root setting covers everything under it**, so `.backups/` is
  excluded from Time Machine and iCloud device backups by default, together
  with the rest of the data folder, and included only if the clinician turns
  the exclusion off. A released build therefore makes no backup by default:
  the clinician arranges one (to an encrypted disk). These copies, Time Machine
  and exports can still hold a patient after the patient is deleted in the app.
- **It is hidden.** `.backups/` does not show in Finder (older builds' `Backups/`
  did; Cmd-Shift-. shows hidden files). The app should say where backups live
  rather than rely on the user finding the folder.
- **Older installs are adopted, not rewritten.** On first use,
  `BackupLayout.adoptLegacy` moves `Backups/*` to `.backups/migrations/`,
  `.snapshots/*` to `.backups/snapshots/`, and any archive written flat in
  `.backups/` to `.backups/archives/`. Each file moves with a single rename; a
  name that already exists at the destination is skipped (never overwritten);
  nothing is deleted except an old folder that is empty afterwards (a lone
  Finder `.DS_Store` doesn't count). It never throws, is idempotent, and returns
  a report of what moved, what was skipped and what failed.

### What is sealed, and what is not

| Copy | At-rest form |
| --- | --- |
| Migration pre-images and rolling snapshots | Field values keep the live database's form: sealed under the same DEK when encryption is on, plaintext fields when it is off. |
| **Pre-encryption-change snapshot when *enabling* encryption** | Taken under the outgoing (plaintext) protector, so it is plaintext PHI. It is deleted as soon as the live DB is re-sealed; if the conversion fails or is cut short it is kept as the way back, and deleted once the next unlock has sealed the live DB and every record in it opens. |
| Encrypted archive | Whole file sealed with the user's key. |

### Why this is affordable

The expensive PHI (audio, transcripts) is **immutable and referenced by id** — a
migration rewrites the structured DB and small JSON, never the audio. So a
pre-migration snapshot is a `VACUUM INTO` of the SQLite file plus a copy of the
patient/session JSON, not a copy of gigabytes of recordings. A snapshot keeps
the live database's at-rest form (see "What is sealed" above), and it sits inside
the data root, so it follows the data root's system-backup exclusion setting
([HIPAA-SAFEGUARDS.md]).

### Transactional guarantees already in place

- Every migration step runs inside `BEGIN … COMMIT`; any failure rolls back, so
  the schema is either fully at the target version or fully unchanged. SQLite's
  DDL is transactional, and each baseline step is idempotent
  (`CREATE … IF NOT EXISTS`), so an interrupted upgrade re-runs cleanly.
- A newer-than-latest database is refused at open rather than rewritten, so an
  older build can never downgrade-corrupt a file a newer build wrote.

### When the database can't open: fail loudly, diagnose, never delete

`SQLitePersistenceCore(opening:)` / `CommentStore(opening:)` throw a typed
`DatabaseOpenFailure` (`cannotOpen`, `lockedOrDiskFull`, `schemaNewerThanApp`,
`migrationRefused`, `migrationFailed`, `corrupt`, `unknown`) whose reason text is
PHI-free. `AppModel.databaseState` publishes it, and the main window shows a
non-blocking but unmissable banner ("Notes and chat can't be saved right now")
with numbered steps specific to the failure kind (`DatabaseFailureGuidance`).
The steps never lead with anything destructive: for a damaged file they say to
copy the data folder aside first, then restore a snapshot by renaming the damaged
file and copying the snapshot in. Chat and note saves that fail against an open
database raise a "couldn't save" notice too, rather than being discarded.

**Aletheia Doctor** (production tier; Help menu, Settings, and the banner) re-checks
all of this on demand — data folder present/readable/writable and free space,
database open + schema version + `PRAGMA integrity_check` (count only), keystore,
snapshot age, transcription-model file, and the existing `ToolHealth` rows — and
offers a "Copy Report" that contains no patient names, session names, note text or
file names below the data folder, with the home directory shown as `~`.

### Interaction with encryption (Part 1)

A snapshot is only useful if it is recoverable. A snapshot taken while
encryption is on is sealed under the **same DEK** as the live data, so all of
Part 1's recovery paths cover it too — the backup a clinician might need after a
bad update is openable by exactly the keys that open everything else. Losing the
passphrase must not orphan the safety copy, which is another reason the device +
escrow paths matter. (One deliberate exception: the plaintext pre-image taken
when *enabling* encryption is removed once the conversion succeeds, so no
readable copy is left beside the keystore.)

---

## Sequencing

1. **This PR** — DB `user_version` + `SchemaMigrator` (ordered, transactional,
   refuse-newer). The versioning foundation for everything above.
2. Snapshot-before-migrate — **done** (`MigrationBackup` + core), and all local
   backups now share one layout (`.backups/`, `BackupLayout`). Next:
   attest-then-prune + Restore UI, and snapshotting the small JSON too.
3. Device-KEK keyslot hardening (`SecAccessControl` biometrics; promote to a
   `Wrapping`), passphrase-saved confirmation, and the recovery-paths view.
4. Cloud escrow slot: not offered; listed only as a design idea.
5. Whole-folder atomic backup (Arch v2 (7), #70).
