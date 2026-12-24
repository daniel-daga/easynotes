# Play Console declarations (draft)

> **All 11 entered in Play Console, 2026-12-10.** Answers derived from the
> code and docs as of `0c9f533` and confirmed by the developer: privacy policy
> URL (1), app access (2), ads (3), content rating (4; the developer accepted
> the IARC terms; result PEGI 3 / USK 0 / ESRB Everyone, descriptor
> "Interactive elements: chats"), target audience 18+ (5), data safety (6),
> government apps (7), financial features (8), health (9), category
> "Effizienz" with contact email and website (10), store listing (11; icon and
> feature graphic labelled as made or edited with AI, the developer confirmed
> the icon is AI-made and the feature graphic contains it; phone screenshots
> not labelled), and the advertising ID (no).
>
> **Sent for review 2026-12-10** together with the first closed test:
> track "Geschlossener Test - Alpha", vc 1014 (0.1.14), 177 countries,
> testers via the Google Group `testers-community@googlegroups.com` (what
> testerscommunity.com asks for: Google Groups, not an email list; first set
> to the email list "testers", switched minutes later, which restarted the
> review the same day), feedback to easynotes@fraisl.eu. Production access needs
> ≥12 of them opted in for ≥14 days, then an application in the dashboard.
> Keep this file in step with the console.

Facts the answers rest on:

- Permissions (`app/android/app/src/main/AndroidManifest.xml`): `INTERNET`,
  `POST_NOTIFICATIONS`, `RECEIVE_BOOT_COMPLETED`, `RECORD_AUDIO` (voice notes),
  `SCHEDULE_EXACT_ALARM` (reminders, see `docs/android-release.md`); the
  camera is used by `mobile_scanner` for QR codes, on the device, and by Google
  Play services for the document scanner, under their own permission.
- No analytics, advertising or crash reporting. **ML Kit sends data to Google:**
  `mobile_scanner` brings its barcode reader, and the document scanner is ML Kit
  too. Google
  [lists it](https://developers.google.com/ml-kit/android-data-disclosure):
  device and app information, a per-installation identifier, performance
  metrics, event types and error codes, for diagnostics and usage analytics; not
  the pictures. `EASYNOTES_BILLING` is not set, so the Play build has
  no billing.
- Beta builds on the internal and closed test tracks bake in the default relay
  `https://sync.easynotes.fraisl.eu`, which the developer operates. Note
  contents, labels, reminders and attachments reach it end-to-end encrypted.
  It does see IP addresses (rate limiting, in memory; logged only at `debug`),
  device public keys, opaque note identifiers, request times and sizes
  (`docs/public/privacy.md`, "Encryption does not hide all metadata").
- The "account" is a recovery phrase made on the device; no name, email or
  password. Accounts can be deleted in the app;
  `https://easynotes.fraisl.eu/account-deletion.html` is live.

## App content

### 1. Datenschutzerklärung (privacy policy)

URL: `https://easynotes.fraisl.eu/privacy.html`

Completed 2026-12-10 in `docs/public/privacy.md` and its `.html`: controller
Daniel Fraisl, Austria; the relay `sync.easynotes.fraisl.eu` (netcup VPS,
Germany) named as one EasyNotes operates, offered by Play builds and used only
once sync is turned on; website and mailbox at Stablepoint (hosting.com UK
Services Ltd, server in Frankfurt); Austrian Datenschutzbehörde. It commits the
operator to: server logs with IP addresses deleted after ≤14 days, website logs
≤30 days, relay backups ≤30 days, support mail 12 months after resolution —
the relay server and hosting must actually be configured that way. Deploy with
`store-ops/web.py --app easynotes deploy` before submitting.

### 2. Anmeldedaten (app access)

"All functionality is available without special access." The first run makes
the account on the device; a beta build syncs through the default relay with
its baked-in key, so a reviewer needs no login.

### 3. Anzeigen (ads)

No, the app contains no ads.

### 4. Einstufung des Inhalts (content rating)

Category: utility, productivity, communication or other. Answer "no" to
violence, sexuality, language, controlled substances, gambling. **Yes** to
"users can interact or exchange content": lists are shared with other people
through a link. No location sharing, no digital purchases. Expected result:
everyone / PEGI 3 / USK 0, with the "Users interact" descriptor.

### 5. Zielgruppe (target audience)

**DECIDE.** Suggested: 18 and over only; not designed for children, does not
appeal to children. Choosing any group under 13 puts the app under the Families
policy and its extra requirements.

### 6. Datensicherheit (data safety)

- Collects or shares user data: **yes** (sync sends identifiers to the
  developer's relay).
- Encrypted in transit: yes (TLS, and contents end-to-end).
- Users can request deletion: yes (in-app account deletion; URL above).
- Data types, collected, not shared:
  - **Device or other IDs** — device public keys and opaque note identifiers.
    Purpose: app functionality. Optional: yes (the app works without a relay).
    Processed ephemerally: no.
  - **To add in the console, not entered yet (2026-12-24):** what ML Kit sends.
    Under "Device or other IDs" the purpose **Analytics** as well, for the
    per-installation identifier, and no longer optional; and **App info and
    performance → Diagnostics**, purpose Analytics. Check Google's list above
    while entering it. This was already true of the QR code reader.
- Not declared: note text, lists, labels, reminders, voice recordings, images
  and attachments. They leave the device only end-to-end encrypted, which
  Google's data-safety guidance does not count as collection; confirm against
  the current help text when entering it. IP addresses are not a separate data
  type in the form.
- Account creation: "My app lets users create an account" → **yes**, method
  "other" (recovery phrase); deletion URL
  `https://easynotes.fraisl.eu/account-deletion.html`.

### 7. Behörden-Apps (government apps)

No.

### 8. Finanzfunktionen (financial features)

None.

### 9. Gesundheit (health)

None.

## Store presence

### 10. App-Kategorie und Kontaktdaten

- App or game: app. Category: **Productivity** ("Effizienz" in the German console).
- Email: `easynotes@fraisl.eu` (repo variable `EASYNOTES_SUPPORT`).
- Website: `https://easynotes.fraisl.eu`.
- Phone: **DECIDE** (optional; it is shown publicly — suggested: leave empty).

### 11. Store-Eintrag einrichten

Entered and saved as a draft on 2026-12-10 from
`fastlane/metadata/android/en-US/`. Remaining: the "Erklärung zu KI-Assets" in
its review step — **DECIDE**: were the icon (and the feature graphic, which
contains it) made or edited with AI? Then "Speichern".

The listing text and the phone screenshots changed after that draft. Copy both
from `fastlane/metadata/android/en-US/` again; the screenshots are drawn by
`just store-screenshots`, not generated by AI.

## Outside these eleven

- **Exact alarms**: Play asks separately under App content → sensitive
  permissions; the case is in `docs/android-release.md` ("Exact alarms").
- The internal track keeps working without any of this; review only matters
  for the closed test and production.
