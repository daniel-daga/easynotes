# EasyNotes privacy policy

**Last updated: 24 December 2026**

This notice explains what happens to information when you use the EasyNotes
app, its sync server, or the EasyNotes website. EasyNotes is a local-first,
end-to-end encrypted notes app. It does not ask you to create an account with a
name, email address or password.

## Who is responsible

The controller for the EasyNotes website, the EasyNotes relay at
`sync.easynotes.fraisl.eu` and messages sent to EasyNotes support is Daniel
Fraisl, Austria. Contact: [easynotes@fraisl.eu](mailto:easynotes@fraisl.eu).

The EasyNotes builds on Google Play offer sync through that relay. The app does
not connect to it until you turn sync on. You can also use the app without sync,
or choose a relay run by someone else. Another relay's operator is responsible
for that relay and its own privacy practices; this notice does not cover it.

## Notes and app data

Notes, lists, labels, reminders, account settings and attachments are created
and managed on your device. The recovery phrase is generated and displayed on
your device. EasyNotes has no analytics, advertising or crash-reporting
service of its own; the scanners on Android are described below. Reminders are
scheduled on your device.

If you use EasyNotes without sync, the app does not send your notes anywhere.
If you turn sync on, the app encrypts note contents and attachments on your
device before sending them. The relay stores and forwards encrypted data; it
does not receive the keys needed to read note titles, text, labels, colours,
reminders or attachment contents. Your recovery phrase is not sent to the
relay. It derives information used to protect and find your encrypted account
document; that encrypted document is synced like other data.

## Scanning documents and QR codes

You can scan a document into a note, or a QR code to move an account. The
camera is used only while you scan, and the pictures are processed on your
device. A scanned document is encrypted like any other attachment, and its
unencrypted file is deleted once it is attached.

On Android, scanning uses Google's ML Kit, and the document scanner is part of
Google Play services. According to Google, ML Kit does not send the pictures or
what is in them to Google. It does send Google technical information for
diagnostics and usage analytics: the device's manufacturer, model and system
version, the app's name and version, an identifier for the installation that is
not meant to identify you or your device, and performance and error data. See
[Google's ML Kit terms](https://developers.google.com/ml-kit/terms) and
[privacy policy](https://policies.google.com/privacy). On an iPhone or iPad,
Apple's system scanner makes the document.

## The EasyNotes relay

Encryption does not hide all metadata. When you sync through the EasyNotes
relay, it processes:

- the IP address your device connects from,
- device public keys and opaque note identifiers,
- which devices are linked to which identifiers, and sharing requests,
- request times and data sizes,
- the encrypted notes, attachments and account document themselves.

We use this only to store and deliver your encrypted data, to let the people
you share a list with receive it, and to protect the relay against abuse. The
relay uses IP addresses to limit how much one address can send; it holds them
in memory for that and does not write them to its logs in normal operation.
Server logs that do contain IP addresses are deleted after at most 14 days,
unless they are needed to investigate a specific attack. The legal basis is
providing the sync service you turned on (GDPR Article 6(1)(b)) and our
legitimate interest in keeping it secure (Article 6(1)(f)).

The relay runs on a virtual server rented from netcup GmbH, Karlsruhe, Germany
([privacy notice](https://www.netcup.com/de/kontakt/datenschutzerklaerung)),
which processes the data on our behalf in Germany.

People you share a list with can read and copy information they receive.
Removing access or deleting an account cannot erase copies already stored on
their devices.

## Website and support messages

When you visit this website, its hosting provider receives ordinary request
information such as your IP address, the page requested, the time of the
request, and browser or device details. The website does not set cookies and
uses no analytics. The site is hosted by Stablepoint, operated by hosting.com
UK Services Ltd, London, United Kingdom
([privacy notice](https://kb.stablepoint.com/choosing-stablepoint/legal/privacy-policy)),
on a server in Frankfurt, Germany. Its server logs are kept for at most 30
days.

If you email support, EasyNotes receives your email address and what you
include in your message, including any attachments. We use it to reply and
handle the request. The support mailbox is hosted by the same provider. We keep
support messages for 12 months after the request is resolved, unless a longer
period is needed to meet a legal duty or to establish or defend a legal claim.
Do not include note contents, recovery phrases, passwords or other secrets in a
support email.

The legal basis for website logs and support messages is our legitimate
interest in running a secure website and answering people who contact us
(GDPR Article 6(1)(f)). We do not use support messages for advertising. We do
not sell personal information.

## Recipients and international transfers

netcup (relay) and Stablepoint (website and email) process information on our
behalf to provide those services. The relay and website servers are in
Germany. hosting.com UK Services Ltd is based in the United Kingdom, for which
the European Commission has adopted an adequacy decision.

When you share a list, its encrypted data is sent to the people you invite
through the relay. Google Play and other download services process information
under their own privacy policies when you obtain or update the app.

We disclose information to authorities only where a law requires it.

## How long information is kept

Your local notes remain in the app's storage on your device until you delete
them or clear that storage. On the EasyNotes relay, your encrypted data stays
until you delete it. Deleting your account removes the lists you own and your
encrypted account document from the relay. Encrypted copies in relay backups
are deleted within 30 days. A small opaque deletion marker may remain on the
relay to stop an old device from re-creating deleted data.

Support emails, server logs and website logs are kept for the periods stated
above.

## Your choices and privacy rights

You can use the app without creating an identity account and without sync,
delete notes, and delete your account in the app. See the
[account deletion page](https://easynotes.fraisl.eu/account-deletion.html) for
the steps and limits.

You may contact [easynotes@fraisl.eu](mailto:easynotes@fraisl.eu) to exercise
your rights. Under the GDPR you have rights to access, correct, erase or
restrict your personal data, to object to processing based on legitimate
interests, and to data portability, subject to the conditions and exceptions
in the law. You may also complain to the Austrian data protection authority,
the [Datenschutzbehörde](https://dsb.gv.at/), or to the authority where you
live.

Because the relay only holds encrypted data and opaque identifiers, we cannot
identify a person from a recovery phrase or read note contents. To act on a
request about relay data, we may need you to use the app's own functions, such
as deleting your account.

## Security and changes

The app encrypts note content before it leaves your device, but no software,
device or network can be guaranteed secure. Keep your device protected and
store your recovery phrase somewhere safe. The EasyNotes app has not received
an independent external security audit.

We may update this policy when the app or its services change. The date at the
top shows when it was last revised. The current version is at
[https://easynotes.fraisl.eu/privacy.html](https://easynotes.fraisl.eu/privacy.html).
