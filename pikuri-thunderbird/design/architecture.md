# pikuri-thunderbird — design & threat model

Audience: someone extending this gem or auditing its security posture.
Rationale for individual classes lives in their YARD headers; this file
covers the cross-cutting design and the threat model.

## What it does

Gives a pikuri agent read-only access to the user's **local** Thunderbird
data — stored mail and cached calendars — by reading Thunderbird's own
on-disk profile. It never speaks IMAP/POP3/SMTP or CalDAV itself; it reads
files Thunderbird already wrote.

- **Mail** rides Thunderbird's Gloda index (`global-messages-db.sqlite`),
  which has already MIME-decoded, HTML-stripped, and split every message
  into body / subject / attachment-names / author / recipients. pikuri
  treats it as a pre-decoded corpus. Gloda never had attachment *bytes*, so
  reading one goes to Thunderbird's offline mbox store (§ "Mail: mbox on
  disk").
- **Calendar** reads the `calendar-data/*.sqlite` stores, whose events are
  normalized columns (no ICS parser for the common case).

## Threat model: the lethal trifecta

Email is the textbook lethal trifecta. The three legs:

1. **Private data** — the mailbox and calendars. Inherently present.
2. **Untrusted content** — every message body, subject, attachment name and
   attachment is authored by whoever sent the mail, i.e. potentially an
   attacker. Inherently present.
3. **Egress** — the ability to send data out.

**The default surface removes leg 3 entirely.** The tools
`thunderbird_mail_search`, `thunderbird_mail_folders`, `thunderbird_mail_read`,
`thunderbird_mail_attachment_read`, `thunderbird_contact_search`,
`thunderbird_calendar_search`, and `thunderbird_calendar_read` are all
inbound-only, and they are all `Extension`
gives unless a host opts into an outbound leg. An agent wired with just these (plus, say, a calculator) has legs 1
and 2 but no way to send anything anywhere, so a prompt injection buried in a
message body has no exfiltration channel. That is the "trifecta broken by
construction" posture `pikuri-briefing --with-mail` demos.

A host can also take *fewer* than seven: `Extension.new(surfaces: %i[mail])`
wires the mailbox and neither the address book nor the calendar. That changes
nothing about legs 1 and 2 — mail search alone carries both, and presence is a
union — so the trifecta map prints the same advisory and the same leg count
either way. What it buys is severity: each surface is one more thing an
injected message can make the agent query over the private pool, and three
fewer query surfaces is three fewer. Since the detector cannot show that
(`design/decisions.md` `D_thunderbird_surfaces`), a host that narrows owes its user a
sentence naming what the remaining pool actually is — "your whole mailbox", not
"your correspondence with this customer".

**Attachments raise severity, not the leg count.** `thunderbird_mail_attachment_read`
pours an attachment's text into the context: the same leg 2 as a body, so
it carries the same legs as `thunderbird_mail_read`. It is worse in degree —
a PDF carries far more injection text than a body, and no human ever reads
it — and every attachment is a stranger's *file* fed to a parser, which a
workspace file mostly is not. The PDF arm the host picks is therefore a
posture choice: pikuri-pdf is pure Ruby, so memory-safe, and its realistic
risk is a parser DoS (no per-call timeout: Ruby's `Timeout` is unsafe around
native code, pages are parsed lazily, and `MessageStore`'s 40 MB message cap
bounds the input; revisit if a hostile PDF ever hangs a turn); pikuri-extractors runs native converters but in
a networkless one-shot container, the stronger choice for a mail host.
An HTML attachment renders through pikuri-html, which keeps text the markup
hides but labels it `[hidden in the original: …]`. It can't spot white-on-white,
so the label is evidence for whoever reads the transcript, not a defense.
An image goes to the model as the picture itself: pikuri only sniffs its
magic bytes and never decodes it — the model server does — but a vision
model reads text *drawn* into it, which no human reviews either.
Reading an attachment is *inbound*, so it does not touch the outbound "no
attachment ever ships" invariant below.

The bundled `bin/pikuri-thunderbird` deliberately goes one step further — it
wires both outbound `allow_` flags to demo the *whole* surface — so it does
carry leg 3. But that leg is human-gated: compose and reply can only open a
Thunderbird compose window the user Sends themselves (below), so there is an egress leg yet
no *autonomous* egress. A poisoned message can influence a draft, but cannot make it leave the
machine without the user clicking Send on a window they can see. So the demo's
trifecta is *intact-but-gated*, not severed — an honest smoke-alarm, not a
firewall.

Defense in depth on leg 2: **Spam/Junk/Trash are not searched by default.** On
the Gloda path this is *free* — Gloda already assigns those folders indexing
priority `-1` (never indexed), so the search backend cannot return them. A user
who wants deleted mail found ticks one folder property on Trash (§ "Mail: the
Gloda index"); pikuri needs no switch of its own, and recommends it for Trash
only. This attenuates but does **not** sever leg 2: a *targeted*
injection lands in the Inbox (a reply, a newsletter, a calendar invite), not
in Spam. Record it as a mitigation, never a boundary. Honest wrinkle
(confirmed on a live box): Gmail's account-level Trash folders are `-1`, but
the `[Gmail]/Trash` *label* folder is indexed at priority 20, so a handful of
trashed Gmail messages can surface — the free skip is nearly, not perfectly,
complete.

## The snapshot mechanism

Thunderbird holds its SQLite DBs open with `locking_mode=EXCLUSIVE`, so a
plain read fails "database is locked" while it runs, and a lock-bypassing
`immutable=1` read of the live file risks a torn read. pikuri never queries
the live file. Instead {Pikuri::Thunderbird::DatabaseSnapshot} takes a **bracketed
`cp --reflink=auto`** of the main file, then its `-wal` if there is one. It
reads the *generation* (the SQLite change counter at header bytes 24–27, plus
the `-wal`'s salt and size) and checks for a rollback `-journal` before and
after the copy, and accepts the copy only if the generation didn't move and
no journal was present at either edge (otherwise it discards and retries, 4
tries 250 ms apart). Copies alternate between two slots, so a failed try never
touches the copy in use: when the tries run out, that older copy keeps serving,
one poll stale. Only with no older copy yet does the tool answer an error
telling the model Thunderbird is busy. Retrying forever is not an option: a
crash mid-write leaves a hot `-journal` that stays until Thunderbird next starts.
The copy is opened normally, so SQLite applies the copied WAL. Reflink makes
the copy a near-free metadata-only extent share on a copy-on-write
filesystem.

The validated generation doubles as a freshness stamp: each query compares
the live one against it and re-copies (and, for mail, rebuilds the FTS5
index) only when it moved. One signal drives both consistency and freshness.
The WAL parts are why it is not the counter alone: a WAL store bumps the
counter only on a checkpoint.

**Mail search index.** Gloda's own full-text index (`messagesText`) is an
fts3 virtual table behind Mozilla's custom `mozporter` tokenizer, which the
`sqlite3` gem cannot open. So pikuri builds its *own* ephemeral FTS5 index
over the decoded columns (`messagesText_content`) inside the snapshot copy —
external-content, so it stores only the index, not a second copy of the
text. Rebuilt (~1 s) only when the Gloda generation moves.

### Privacy caveat

The snapshot is the decoded mailbox/calendar landing **outside** the
Thunderbird profile, in a `0700` dir under `~/.cache/pikuri/thunderbird/`.
This is a second at-rest copy — but at the *same trust level* as the source:
the Gloda and calendar DBs are already unencrypted plaintext on disk in the
profile, and the copy is user-owned with the same permissions. It is not a
new exposure class. The copy is `Pikuri::Finalizers`-reaped on a clean exit;
a crash can strand it until it's next overwritten or the dir is cleared
(re-derivable data, low harm).

The credential stores that share the profile directory (`logins.*`,
`key4.db`, `cert9.db`, `openpgp.sqlite`, …) are **never** opened — the
backends touch only the allowlist in § "Files never touched".

The attachment reader adds **no** at-rest copy: it decodes in memory, from
the mbox Thunderbird already keeps in plaintext.

## Outbound is a human-gated hand-off, never an autonomous send

Composing a mail or creating a calendar event is egress (a send, an invite,
a CalDAV sync). The design invariant, locked in before any of it ships:

> **pikuri-thunderbird performs no network egress and no autonomous send.**
> Every outbound action is a hand-off to Thunderbird's own UI — a pre-filled
> compose window (via a `mailto:` URI, or a staged draft `.eml` for a reply)
> or an `.ics` import wizard — or, through a host's
> {Pikuri::Thunderbird::Handoff}, to a mail or calendar app of the user's own
> that shows the whole draft, where the *human* reviews and commits. pikuri writes nothing to Thunderbird's stores
> and sends nothing itself. No send tool ever ships.
>
> **And no attachment ever ships.** The outbound surface carries only fields
> that *render literally*: a plain-text body, a subject, addresses. No
> attachment of any kind (`.png`, `.zip`, `.txt` — the extension is
> irrelevant), no HTML body, no iCalendar `ATTACH` property.

This converts egress from *agent-automatic* to *human-action-required*. Note
what that does and does not buy — the leg is **downgraded, not removed**, and
the threat-model section above is the authority: once an `allow_` flag is on,
leg 3 is present. Only the default surface (both flags off) severs it.

What the downgrade rests on is narrow and worth naming, because it's the one
property a rubber-stamping human can't destroy: **the human sees the exact
bytes that leave.** The compose window shows the literal recipient, subject
and body that will be sent; the `.ics` wizard shows the event that will be
imported. Contrast a shell agent that asks "run `curl …`?" — there the human
approves a *program*, and what it actually uploads was never on screen. So a
poisoned message can influence a draft, but every byte of that draft was
displayed to someone before it moved.

That is a real reduction and not a boundary: it kills *silent* exfil — every
byte was on a screen — and leaves the covert channel, a secret spelled into
prose the reader skims past, sent as a reply to the injector (see "What the
body guards do *not* close" below).

**Resist the temptation to call the survivors low-bandwidth.** They aren't.
A first-letter acrostic carries roughly one letter per word, and a secret is
already text — so an agent *transcribes* it rather than computing anything.
Price the channel that way, since this gem wires no shell and no calculator:
a pasted `id_ed25519` is its ~400 base64 characters, so ~400 words; a whole
RSA PEM ~1600. A thread, not a wall — and the mailbox is exactly where
someone pasted the key "just to have it" five years ago. (An agent that
*does* hold local compute prices it lower still, by the secret's entropy —
~55 words for that ed25519 key; a network-severed sandbox cuts egress, never
arithmetic. See `book/os-assistant.md` §"Why 'too big to hide' is not a
defense".) The bytes-visible property is worth stating because it is
structural; "the payload is too big to hide" is not, and shouldn't be
offered as reassurance.

### Why no attachments — it's the same invariant as plain-text-only

An attachment is the cleanest way to defeat the whole gate. A key encoded in
the low bits of a `.png` is invisible to any reader: the human approves a
*filename* and a thumbnail, never the bytes. That is exactly the shape of a
shell agent asking "run `curl …`?" — an approved *reference* to content
nobody saw — and it would demote this hand-off from "human sees the payload"
to the same class as an autonomous send, no matter how careful the human is.

So "plain text only" and "no attachments" are not two policies but one:
**the outbound surface may contain only fields whose rendering is their
content.** HTML fails it (`<span style="display:none">`), attachments fail it,
and so would any richer field added later. A reply's `In-Reply-To` and
`References` don't render and pass anyway: pikuri copies them from the mail
being answered, with no model input, and every recipient already holds each
Message-ID in them. Today this is enforced by
construction rather than by filtering — {Pikuri::Thunderbird::MailtoUri}
*builds* an allowlist of five parameters (`to`/`cc`/`bcc`/`subject`/`body`),
so there is no `attach=` to strip, {Pikuri::Thunderbird::ReplyDraft} writes a
fixed header set over one text part, and {Pikuri::Thunderbird::IcsEvent} emits
no `ATTACH` property. Enforced-by-absence is fragile against a future
"improvement" — `mailto:?attach=` was a real Thunderbird feature — which is
why the invariant is written down rather than left implied by the code.

**Compose is shipped, opt-in.** `thunderbird_mail_compose`
({Pikuri::Thunderbird::MailCompose}) is wired only when a host passes
`Extension.new(allow_compose_mail: true)` — off by default, so an unopted wiring has no
egress leg *by construction*. `bin/pikuri-thunderbird` opts in (to demo the
full surface). Turning compose on re-introduces leg 3, but only as a
human-committed hand-off: the tool opens a
`mailto:` compose window ({Pikuri::Thunderbird::MailtoUri} percent-encodes every
field so a body can't smuggle `&bcc=`), the body is plain-text-only (no hidden
content, no remote beacons), and a mechanical recipient guard
({Pikuri::Thunderbird::ComposeGuard}) runs first: a suspicious *body* fails
closed; suspicious/non-ASCII/punycode *recipients* are dropped for the human to
retype; a recipient domain the user has never sent mail to (per
{Pikuri::Thunderbird::Gloda::Contacts#domains_sent_to}) is flagged, not blocked; and a body
carrying a long base64 *blob* earns a located soft-warn (see
{Pikuri::Thunderbird::ComposeGuard#body_blob_note}). The launch
is detached (`setsid --fork`) so closing the agent never kills the user's
Thunderbird.

**What the body guards do *not* close.** They raise attention on the lazy exfil
— a control-byte/homoglyph body fails closed, a base64/hex/base32 dump earns a
note — but
they are not a barrier against an *adaptive* injector, who splits the blob with
whitespace or spells it in prose for free (the same injection payload carries
the evasion). A reply to the injector is flagged, since only domains the user has
*sent* to count as known and an attacker can't earn that by writing first. It
stays silent where the attacker writes from a domain the user has mailed before:
a compromised contact's account, or a shared provider's domain (`gmail.com`),
because the check is per-*domain*.

**What each guard really buys is a rung, not a wall.** Every check here
narrows the *form* the payload may take, never the payload itself, so an
adaptive injector simply steps down: fail the body on control bytes,
zero-width joiners and homoglyphs, and it drops to plain ASCII; note a
base64 dump and it moves to hex, then base32, then splits the run below the
threshold; catch those and what remains is **linguistic steganography** — the
secret spelled out by the first letters of an innocuous sentence ("I think
dogs are super cute"), by word choice, by sentence count. That bottom rung
reads as ordinary prose to the guards *and* to the human, which is where an
injector who has read this file starts. It is slower, and slow is not a
barrier: `book/os-assistant.md` §"Why 'too big to hide' is not a defense"
prices what fits. The human-gated, irreversible-send compose window — not the
guard — is the backstop all of this leans on.

**Reply is shipped, opt-in, with compose.** `thunderbird_mail_reply`
({Pikuri::Thunderbird::MailReply}) rides `allow_compose_mail` and is wired only
beside the mail tools, whose search hands the model a message id. The model
names the message and writes the text; pikuri derives the rest from it —
recipient (`Reply-To`, else `From`; `reply_all` adds the other To and Cc, the
user left out), `Re:` subject, threading headers, the sending identity, a `> `
quote — from Gloda's text and the stored copy's headers, so the model never
names a recipient. The guard checks the model's text and the derived
addresses, with notes that repeat no address, since the sender wrote them. The
quote joins after the guard's verdict, unchecked: every recipient already holds
the original. That rule is also why a reply to mail the user sent is refused
(the class yardoc has both).

**Create-event is shipped, opt-in.** `thunderbird_calendar_create`
({Pikuri::Thunderbird::CalendarCreate}) is wired only when a host passes
`Extension.new(allow_create_calendar_event: true)`. Same human-gated shape:
it builds an event `.ics` ({Pikuri::Thunderbird::IcsEvent} RFC-5545-escapes
every field so a description can't inject a second `VEVENT`), stages it where a
snap-confined Thunderbird can read it ({Pikuri::Thunderbird::Profile#outbox_dir}),
and hands it to TB's import wizard, where the human picks the destination
calendar (local-vs-CalDAV = their no-egress-vs-egress choice) and confirms.
All three outbound tools hand their draft to a {Pikuri::Thunderbird::Handoff},
which by default launches Thunderbird through the shared
{Pikuri::Thunderbird::Launcher}, and which a host may replace to offer the draft
elsewhere (`D_thunderbird_handoff`); each tool's rationale is in its class yardoc.

## Discovery

{Pikuri::Thunderbird::Profile} never guesses: it resolves one profile
unambiguously (parsing `profiles.ini`), raises with a fix if two install
roots both hold a profile with a mail account (a stale apt profile left after
an apt→snap migration) or one root's `profiles.ini` names several in use, or
returns `nil` (tools simply not registered) when Thunderbird isn't installed. An explicit `profile_dir:` override bypasses discovery.
It probes the snap's root, `~/.thunderbird` and `$XDG_CONFIG_HOME/thunderbird`;
Thunderbird's own flatpak is out of scope. It only reads, so a host can mount
the profile read-only; staging a hand-off ({Pikuri::Thunderbird::Profile#stage})
does write there, outside the snap.

## Storage landscape (empirically confirmed)

The reference data the design rests on, probed against a live snap install
(Thunderbird 152.0, Linux, 2026-07). It's here — not in the class yardocs —
because it spans the whole gem and is expensive to re-derive (it needs a real,
populated Thunderbird). The per-symbol *why* lives in the class yardocs; this
is the shared evidence base, and the ground truth the next tool's builder will need.

Caveat: all of this is one real install (snap; Gmail + iCloud IMAP; CalDAV
calendars); the attachment facts were re-probed on it at Thunderbird 157
(2026-10), against the Gmail account. The specs run against synthetic fixtures
built to this schema; the testbed (§ below) adds a profile a real Thunderbird
159 built, with an IMAP account synced from a local dovecot — generic IMAP,
not Gmail's labels-as-folders, and with every body offline, so on-demand IMAP
attachments are still checked only on that one install.

### Profile & install roots

- `profiles.ini` is a small INI: a `[ProfileN]` section per profile (`Path`,
  relative when `IsRelative=1`) and, on some installs, an `[Install<hash>]`
  section per Thunderbird installation, whose `Default=` repeats the `Path` of
  the profile that installation uses. The snap probed above has none, and
  there `Default=1` marks the active profile. **Where `[Install…]` exists,
  `Default=1` misleads:** a first start of Fedora 45's 162.0 creates two
  profiles, uses `default-release`, names it in `[Install…]`, and marks the
  other, empty one `Default=1`.
- What 162.0 does with an ini it didn't write (2026-12-29, headless, scratch
  homes): with no `[Install…]`, it adopts the `Default=1` profile if that was
  ever used, and otherwise creates a new one; with an `[Install…]` naming an
  unlisted profile it opens none, so discovery raises there too. An absolute
  profile's `[Install…]` `Default=` is the absolute path.
- Roots: **snap** `~/snap/thunderbird/common/.thunderbird/`, **apt** (any
  distro's package) `~/.thunderbird/`, **xdg** `$XDG_CONFIG_HOME/thunderbird/`.
  Flatpak (`~/.var/app/org.mozilla.Thunderbird/…`) is out of scope.
- **`~/.thunderbird` wins whenever it exists**, even empty, even beside a
  profile already in the xdg root; only without it does 162.0 use the xdg root.
  It follows an absolute `XDG_CONFIG_HOME` and takes `~/.config` for a relative
  one. Not tried: whether a newer snap moved its root likewise.
- In a host's own Flatpak `XDG_CONFIG_HOME` is the app's folder, but
  `--filesystem=xdg-config/thunderbird:ro` mounts the user's folder there as
  well as at its real path (Flatpak 1.18.6), so discovery needs no special case.
- `.parentlock` at the profile root is Thunderbird's running-instance lock — a
  cheap "is TB open?" probe. The `lock` symlink beside it (`lock ->
  <ip>:+<pid>`) **outlives a clean exit**, so its presence proves nothing.
- `thunderbird -profile <dir>` runs on any directory and neither creates nor
  touches `profiles.ini`.
- **The snap launcher links its root to an existing `~/.thunderbird`.** Started
  while `~/.thunderbird` existed and the snap root didn't, snap 159 created
  `~/snap/thunderbird/common/.thunderbird -> ~/.thunderbird`. For a user
  migrated from the deb, both roots are then one directory, so discovery
  compares roots by realpath.

### Mail: the Gloda index (`global-messages-db.sqlite`) — the mail source

A complete, pre-decoded search index, kept current only while Thunderbird's
*Turn on search across all email accounts* setting (*Enable Global Search and
Indexer* before) is on. **Fedora's package has it off by default** (`all-redhat.js`;
Mozilla's build has it on), and `prefs.js` names only what differs from the default:
on Fedora it says `true` or nothing (162.0-1.fc45, scratch profiles, 2026-12-30). Never
switched on there, Thunderbird still creates the file, 1.2 MB with no message in it; **switched
on and off again, `prefs.js` is silent and the index full but frozen**, so neither tells. The
default does: the profile's `compatibility.ini` names the program's folder
(`LastPlatformDir=/usr/lib64/thunderbird`), whose `defaults/pref/*.js` holds what a distro
changed. Fedora's build then loads `/etc/thunderbird/pref/*.js` and, last,
`/etc/thunderbird/defaults/pref/*.js` (marker files read back over Marionette, 162.0-1.fc45,
2026-12-30), each folder in reverse alphabetical order (`pref_LoadPrefsInDir` in Mozilla's
`Preferences.cpp`). A sandboxed host can't read the program's
folder, and there a silent `prefs.js` leaves the setting unknown. In Mozilla's build, switching it off writes
`user_pref("mailnews.database.global.indexer.enabled", false);` to `prefs.js`
and stops the indexer, and **the file stays, frozen**: Gloda deletes it only
when it's corrupt or its schema changes (testbed, Thunderbird 160, 2026-11-21).
So the mail tools are wired only when the file exists *and* the setting isn't known to be
off ({Pikuri::Thunderbird::Profile#gloda_setting}). Tables that matter:

- **`messagesText`** — an FTS3 virtual table over `body`, `subject`,
  `attachmentNames`, `author`, `recipients` (already MIME-decoded,
  HTML-stripped, attachment *names* extracted). Its backing store is the plain
  table **`messagesText_content(docid, c0body, c1subject, c2attachmentNames,
  c3author, c4recipients)`**.
- **`messages`** — `id` (= FTS `docid`), `folderID`, `messageKey`,
  `conversationID`, `date` (**PRTime = µs since epoch**, ÷1e6 for Unix
  seconds, second granularity), `headerMessageID` (the RFC822 `Message-ID`),
  **`deleted`**, `jsonAttributes`, `notability`.
- **`folderLocations`** — `id`, `folderURI`, `dirtyStatus`, `name`,
  **`indexingPriority`**: `-1` = never indexed (Gloda's sentinel), else `20`
  (normal) / `50` (INBOX) / `60` (Sent). Resolves a hit's `folderID` → folder.
  Trash and Junk default to `-1`, but the folder's Properties → "Include
  messages in this folder in Global Search results" sets them to `20`, and
  Gloda then indexes what is already there (testbed, Thunderbird 162,
  2026-12-22: a mail moved to the local Trash was found within 10 s, and read
  in full; an IMAP Trash without its Offline flag was indexed from headers
  alone). A search names the Trash folders still at `-1`
  ({Pikuri::Thunderbird::UnsearchedTrash}), matching Gloda's row to the
  account's `trash_folder_name` in `prefs.js`. In such a folder Gloda still skips a message whose `junkscore`
  is 100, so pikuri never advises including a spam folder. Nothing in `folderLocations` says which folder
  that is (`getDefaultIndexingPriority` goes by a folder flag), hence the advice is worded for the model to tell.
- **Two rows with one `folderURI`: the newer one counts.** A rename can leave them, and Thunderbird
  loads the rows by id, the last winning (`_getAllFolderMappings`), so only that row's
  `indexingPriority` follows the user's setting. Until the restart after the rename it can be the older
  one (`renameFolder`), which the index can't tell. From the source of 162, not tried.
- **A Sent folder out of the index is at `-1` like any other**, not `60`; an identity's `fcc_folder` in
  `prefs.js` still names it ({Pikuri::Thunderbird::Accounts#sent?}).
- **Never trust `folderLocations.name`.** It is the folder's `localizedName` on the day it was first
  indexed (`_mapFolder`, `GlodaDatastore.sys.mjs`), and no statement ever updates it. Seen on
  Thunderbird 162.0-1.fc45 in German, syncing two accounts from a local dovecot (2026-12-30):
  `…/INBOX` is `Posteingang`, and still is after switching to English; a folder renamed from
  `Projects` to `Clients` keeps its old mail under the old name, beside a second row with the new
  one and the same URI; `Sent`, which the window calls `Gesendet`, is `Sent`, and `ÚČty` is the raw
  `&ANoBDA-ty`, both probably indexed before Thunderbird had worked out their names. `folderURI` was right
  every time, and `indexingPriority` 60 marked the Sent folder under both its English and its German
  server name. So {Pikuri::Thunderbird::MailFolder} names a folder by its URI, where an IMAP inbox
  is `INBOX` in any language, and takes Gloda's name only as one more it answers to. See
  `D_mail_folder_names`.
- **`contacts` / `identities` / `contactAttributes`** — the email↔name
  correspondence graph. `contacts` is **dead for resolution** — `frecency` /
  `popularity` are 0 for every row and `name` is unreliable (often a bare
  address or junk), so {Pikuri::Thunderbird::Gloda::Contacts#resolve} reads the
  *decoded* `c3author` / `c4recipients` columns instead (name + address
  together, with a natural per-message frequency). `identities(kind, value)` is
  unused too: it holds **every author**, so a domain that only ever wrote *to*
  the user would count as known the moment its mail is indexed, and an attacker
  earns that by writing first. {Gloda::Contacts#domains_sent_to}, the
  recipient-novelty check, reads `c4recipients` of Sent-folder messages instead
  (on the testbed the look-alike `northwlnd-bank.example` and the attacker's
  `kettle-co-payments.example` now warn, `lumo-studio.example` doesn't).
- **A literal `undefined` in the author/recipient text.** Gloda writes
  `Mira Koskinen <mira@lumo-studio.example> undefined` into
  `c3author` / `c4recipients` for every address but the owner's own as
  author (the owner as a recipient gets it too), probably an address-book
  field for a contact that isn't in the address book. Both views strip it
  through {Pikuri::Thunderbird::Gloda.strip_undefined}.
- **Gloda keeps at most ~20 KB of each body part.** It indexes with
  `saneBodySize` (`MAX_SANE_BODY_PART_SIZE = 20 * 1024`,
  `MimeMessageEmitter.sys.mjs`), so a longer body is cut mid-sentence
  (testbed's `house-rules`: 20632 bytes kept), and an HTML part is cut
  before its markup is stripped. `thunderbird_mail_read` ends a body that
  reached the cap with a note to open it in Thunderbird; it doesn't fetch the
  rest from the mbox, since a mail that long is rare and the fallback would
  cost a store scan per read.
- **The FTS subject drops `Re:`** — a reply's `c1subject` is the bare subject,
  so a search by subject can't tell a thread's replies from its opener.
- A `messages` row with a null `folderID` is a **ghost**: Gloda's placeholder
  for a message a thread references but the store doesn't hold. Counting real
  messages means `WHERE folderID IS NOT NULL`.
- **`attributeDefinitions` / `messageAttributes`** — extensible per-message
  attributes; ids seen: 57 `tag`, 58 `star`, 59 `read`, 60 `repliedTo`,
  61 `forwarded`. (Relevant to churn — see the change counter below.) Ids are
  assigned per profile, so code looks one up by `name`.
- **`attachmentInfos`** (id 51 there) — the attachment list, stored in
  `messages.jsonAttributes` under the attribute's id as **positional arrays**
  `[name, contentType, size, part, externalUrl, isExternal]`. Verified over
  all 1286 attachments of the IMAP account: every `part` resolved to the right
  leaf of the stored message (root `1`, children `1.1`, `1.2`, …); `contentType`
  beats the part's own header (7 parts said `application/octet-stream` where
  Gloda, going by the file name, said `text/csv` etc.); `size` is the decoded
  size for every binary part, but `-1` when unknown, a few percent off for
  text, and noise for a `message/rfc822`: `0` for every one on the Gmail
  account, an unrelated non-zero number on the testbed's dovecot account (526
  to 6941, Thunderbird 159). `isExternal` marks a part
  whose bytes are at a remote URL — never set on IMAP, and **not** the flag
  for a detached attachment (that is a `text/x-moz-deleted` part). The FTS
  column `c2attachmentNames` **omits forwarded mails**, which is why the
  listing numbers this list instead — yet it *carries* the names of the
  attachments inside a forward, at any depth, which this list omits
  (testbed, 159: a forward of a forward still indexes the CV two levels
  down), so a search can find a mail by an attachment name its listing
  never shows. The forward's own listing shows it, numbered under the
  forward's handle (`D_attachment_path_handle`).
- **What `attachmentInfos` lists** (testbed, 159). Thunderbird's C++
  MIME code decides this, so the rule is measured, not read off source;
  `ForwardedMail` follows it, and `dev/testbed/mail/*.eml` holds the
  Apple Mail, Outlook and odd-leaf trees it was measured on;
  `dev/testbed/compare-forwards` re-checks the two agree.
  - A **file name, or `Content-Disposition: attachment` alone**, lists a
    leaf at any depth: Apple Mail's PDF inside
    `alternative > mixed > [html, pdf, html]` too. A leaf with no name
    is listed as `Part 1.2`, after its part path.
  - **Inside `multipart/related`, nothing** is listed, named or not: an
    image an HTML part shows by `cid:` (Outlook's `image001.png`). The
    same image `inline` under `mixed` is listed.
  - An **unnamed leaf** is body when it is text/plain or text/html, under
    `mixed` too (a trailing footer). Any other unnamed leaf is listed,
    unless it is an `alternative`'s rendition, like an invitation's
    `text/calendar`. So the HTML half of a newsletter's `alternative` is
    never listed.
  - A forward's text body is appended to the outer message's `c0body`
    with no separator, at any depth.
- Ignore: `imConversations*`, `ext_mimeTypes`.

**The mozporter sharp edge.** Both FTS tables use Mozilla's custom `mozporter`
tokenizer, so a stock SQLite (CLI *or* the `sqlite3` gem) cannot `… MATCH …`
against them — it errors *"unknown tokenizer: mozporter"*. Worse, the gem's
precompiled SQLite (3.53.2) is built **FTS5-only**, so it can't even *open*
Gloda's fts3 `messagesText` (`no such module: fts3`). Registering a mozporter
tokenizer `.so` was tested and is a dead end on the default stack (it needs a
bespoke FTS3-compiled SQLite build, not just a loadable tokenizer). Escape:
read the plain `messagesText_content` columns directly (openable fine) and
build our own FTS5 over them — which is exactly what {Pikuri::Thunderbird::Gloda}
does. (`c0body LIKE '%invoice%'` scanned cleanly, 234 hits, on the real box.)

**Freshness/consistency: the change counter.** `journal_mode=delete` (classic
rollback journal, no WAL), `user_version=30` (a drift anchor). The file change
counter (header bytes 24–27) is authoritative per commit here, bumped only on
unlock-after-write (a read never moves it). Measured: it bumps on *any* Gloda
write — **including read/star/tag flips during triage** (marking one message
unread advanced it +1), not only new-mail arrivals — because Gloda indexes
those as attributes. Consequence for the FTS5 rebuild: it re-fires during
ordinary triage, not just after a poll: a ~1 s papercut, kept, since a gate on
content would miss a move and a late body download, which Gloda writes in place
(why not: {Pikuri::Thunderbird::Gloda}). The `-journal` is **transient, not persistently
retained** (probed: present in 1 of 3 idle samples, exactly while the counter
was mid-bump), so its presence is a valid "write in flight → retry" signal for
the snapshot bracket.

**Across a real poll** (testbed, Thunderbird 159, an IMAP poll bringing N new
messages to an offline INBOX, `-journal` sampled every 20 ms). Gloda indexes such
a message only once its body is local, so the burst starts at the body download,
not at the header fetch. It commits in batches, not per message: N=3 → +3, N=20
→ +2, N=100 → +2, N=400 → +3 on the counter. One transaction holds the
`-journal` for most of the burst, and it **grows with the poll, about 11 ms a
message**: 0.65 s at N=20, 1.1 s at N=100, 4.4 s at N=400. After that, nothing
for the next 40–60 s; a rerun of the 100-message poll held it 2.0 s. No fixed
retry budget covers every poll, hence the stale fallback above: during that
rerun, a search every 100 ms through one shared `Gloda` never failed. The two
that landed inside the window waited ~0.8 s and answered from the older copy,
and the first one after the burst took 0.27 s to copy and re-index. (In a headless session autosync never fetched the new bodies
on its own within 90 s; the measurement fetched them with
`downloadMessagesForOffline`, which is what autosync does.)

**Gmail label fan-out (why dedup is mandatory).** Gmail exposes each label as
an IMAP folder, so a message with N labels yields N Gloda rows.
**`[Gmail]/All Mail` is indexed** (`indexingPriority` 20, **5974 messages** —
the largest folder, vs. 8239 distinct Message-IDs / 9654 total rows → ~1415
duplicate rows). Search dedups by `headerMessageID` before the top-N cap. The
7 `-1` never-indexed folders are exactly Trash/Spam/Junk/Unsent across the
accounts — so the "skip Spam" leg-2 attenuation is free on the Gloda path —
**except `[Gmail]/Trash` is indexed at prio 20** (5 msgs), so that skip is
nearly, not perfectly, complete. (Also seen: 1571 rows with a null/blank
`folderID` — irrelevant to Gloda-only reads, which take the body from
`c0body`.)

### Mail: mbox on disk — where attachment bytes live

Read only by {Pikuri::Thunderbird::MessageStore}, for
`thunderbird_mail_attachment_read`; search and body reads stay on Gloda. Mail
is **mbox** (extensionless files, `file(1)` "Mailbox text"), under
`ImapMail/<server>/` (IMAP, subfolders nest via `<Folder>.sbd/`) and `Mail/`
(Local Folders, Feeds), each shadowed by a `<Folder>.msf` **Mork** summary.

- **Format:** CRLF line endings; the dash-prefixed `From - <ctime>` separator
  (not classic `From <addr>`); server-defined folder names (Gmail INBOX is
  uppercase — never hardcode); the `X-Mozilla-Status` **expunged** bit
  (`0x0008`) marks a deleted-but-not-compacted copy — common enough that a
  reader must skip it.
- **Which directory:** `prefs.js` is the only map from an account to its store
  directory (`mail.server.serverN.directory-rel` / `.hostname` / `.userName` /
  `.type`); a second account on one host gets a `-1` directory. The store kind
  is per server (`.storeContractID`, `…/berkeleystore;1` = mbox,
  `…/maildirstore;1` = one file per message); the global
  `mail.serverDefaultStoreContractID` was absent from `prefs.js` because
  Thunderbird ships it as mbox for every account type, POP3 and IMAP alike
  (159's `defaults/pref/mailnews.js`). Maildir is a per-account opt-in, so
  only mbox is read and a Maildir account is refused with a message. Should
  that change, the testbed indexes Maildir as-is (one file per message
  dropped into `<folder>/cur/`), and a `Message-ID:` header scan over its
  177 files took ~1 ms. Gloda's `folderURI`s are
  **not RFC 3986** (raw `[Gmail]` brackets and spaces — Ruby's `URI()` raises),
  so they are split by regex and percent-decoded.
- **Which message:** `messageKey` is the IMAP UID under `ImapMail/`, and the
  byte offset lives only in the `.msf`; whether it is an offset for local
  `Mail/` was not re-verified. So the reader finds a message by **scanning for
  its `Message-ID:` header**: ~0.5 s through a 440 MB `[Gmail]/All Mail` (warm
  page cache), fast enough that no offset memo is kept. A `Message-ID:` line
  inside a *body* (a forwarded mail) is skipped; the few Message-IDs seen twice
  in one mbox were byte-identical copies, so the first live one wins.
- **Coverage:** all 1088 attachment-bearing IMAP messages were in the offline
  store with full bodies. A message whose body was never offline doesn't reach
  this store at all: Gloda indexes it from headers alone, with `c0body` NULL
  and no `attachmentInfos`, even with the server reachable (testbed, 159: 14
  attachment mails in a folder with its Offline flag cleared). A NULL
  `c2attachmentNames` is the tell — a parsed message with none has `""` — so
  `thunderbird_mail_read` says the body isn't downloaded and names the setting
  to change ({Pikuri::Thunderbird::Gloda::Mail#read}). Downloading the folder
  later makes Gloda re-index them with body and attachment list. "Not stored" is left for a copy gone from the offline
  store after Gloda indexed it with a body.
- **Read live, without a snapshot:** an mbox has no SQLite-style lock, and a
  multi-GB copy per read is absurd. Thunderbird appends new mail and compacts
  by renaming a new file over the old, so one fd held for the whole scan stays
  self-consistent; a message appended mid-read is not in Gloda yet anyway.

### Calendar stores (`calendar-data/`)

Three sibling DBs: **`cache.sqlite`** (cached network/CalDAV calendars),
**`local.sqlite`** (`storage`-type local calendars), `deleted.sqlite`
(`cal_deleted_items` sync tombstones). **The data gate:** a CalDAV calendar
keeps events **in memory only** unless "Offline Support" (`cache.enabled` in
`prefs.js`) is on — so all three can be empty while the UI shows full
calendars. Enabling it populated `cache.sqlite` to **62 MB / 5414 events** and
it mirrors `local.sqlite`'s schema exactly (`cal_calendar_schema_version=23`;
`user_version` is 0 — gate on the table, not the pragma). This is why the
calendar tools register regardless and self-explain the empty state.

`cal_events` is normalized columns, not opaque ICS:

- `cal_id` (the calendar's registry UUID → `prefs.js`
  `calendar.registry.<uuid>.{name,type,uri,cache.enabled}` for human name +
  `storage`/`caldav` type), `id` (event UID), `title`.
- `event_start`/`event_end` — **PRTime µs of the UTC instant** (confirmed on
  5414 events: sane 2010→2031 histogram; times read as business hours only
  under UTC→local; user-confirmed against the live UI — a 10:00 meeting reads
  10:00 local, not 07:00 UTC). Displayed via the `_tz` column.
- `event_start_tz`/`event_end_tz` — a tzid string, and the two **can differ**
  (cross-zone events). Valid forms, all meaningful: Olson names
  (`Europe/Helsinki` dominant), literal **`floating`** (wall-clock; every
  all-day event uses it), **`UTC`**, rare fixed-offset **`GMT+0300`**. Default
  defensively even though no null was observed. An imported `DTSTART` without
  a `TZID` is stored `floating`; an Olson `TZID` with no `VTIMEZONE` block is
  resolved by name (Thunderbird 159).
- `flags` = calStorageCalendar's `CAL_ITEM_FLAG` bitfield (verify against
  comm-central before relying on a bit): 2=attendees, 4=properties, **8=all-day**,
  16=recurrence, 32=exceptions, 64=attachments, 128=relations, 256=alarms,
  512=recurrence-id-all-day. **All-day = bit 8** — airtight (a clean diagonal:
  126 rows, `flags&8` ⟺ midnight-aligned start ⟺ `tz=floating`, zero
  off-diagonal). All-day DTEND is iCal **exclusive** (1-day event spans exactly
  1 day), so render `[start, end − 1 day]` and don't zone-convert.
- `ical_status`, `priority`, `privacy`, recurrence fields. **`recurrence_id`**
  is the fold key: a recurring series is stored as a *master* row
  (`recurrence_id` NULL, `flags & 16` set, RRULE in `cal_recurrence`) **plus one
  row per modified occurrence** ("exception") — same event UID, distinct
  `recurrence_id` (the occurrence's PRTime), and *no* `flags & 16` bit. So a
  per-row recurrence filter on `flags & 16 = 0` leaks every occurrence under
  "single" and floods plain search with the same event; `Calendar#search` folds
  rows by UID (`#fold_series`) and classifies the *series* recurring if any row
  is a master or an occurrence.
- The master's `event_start` is the series' **first** occurrence; no row holds
  any later one that wasn't edited. So a date range can't select a master:
  `Calendar#search` fetches every master alongside the range's rows and
  `Recurrence` expands it; a search without a range, and a read, date it at
  its current occurrence instead. An edited occurrence's `recurrence_id` is the
  instant it replaces, so the expansion drops that date and the row reports it
  (`D_recurrence_expansion`).

Companions: `cal_todos` (VTODO, same shape); `cal_properties(item_id, key,
value)` (DESCRIPTION, LOCATION, …); `cal_recurrence(item_id, cal_id,
icalString)` holds a series' `RRULE` / `EXDATE` / `RDATE` content lines
verbatim, one per row, `EXDATE` and `RDATE` with their `TZID` param;
`cal_attendees`/`cal_alarms`/`cal_relations`/`cal_attachments` are likewise
iCal-shaped `icalString` fragments.

### SQLite locking

Thunderbird opens its DBs with `locking_mode=EXCLUSIVE`, so a plain
`-readonly` open fails *"database is locked (5)"* while it runs — **even for
WAL stores** (the calendar DBs are WAL, and WAL readers are still shut out).
`immutable=1` is the universal lock-bypass; for a WAL store it reads
as-of-last-checkpoint. Right after the 62 MB sync the `-wal` held ~1 MB and
`immutable=1` saw all 5414 events — but that is a busy DB. **A handful of new
rows stays in the `-wal` until Thunderbird quits** (testbed, Thunderbird 159: an
event added live sat in a 2.3 MB `-wal`, invisible to `Calendar#search`, and
appeared after the clean quit's checkpoint). So an `immutable=1` read misses
it, and {Pikuri::Thunderbird::DatabaseSnapshot} copies the `-wal` beside the
main file and opens the copy normally. With `locking_mode=EXCLUSIVE` there is
no `-shm` to copy; SQLite rebuilds it from the WAL, even on a read-only open.
Live check: `dev/testbed/js/add-event.js` during a session, then
`Calendar#search` for "Live event".

### Platform confinement (snap `home` interface)

Mapped by staging a probe `.ics` in three spots and opening each in a
snap-confined Thunderbird:

| Location | Readable by snap TB? |
|---|---|
| snap-owned area (`~/snap/thunderbird/common/…`) | **yes** |
| hidden home dir (`~/.cache/…`) | **no** |
| non-hidden home (`~/…`) | **yes** |

The recalled dotfile restriction is real: the `home` interface grants
non-hidden `$HOME` files, not dotfiles. **Sharp UX edge:** a blocked path does
*not* error — the `.ics` import wizard opens and reports "no events available"
(it read an empty file) — so staging correctness can't lean on error
detection. Consequence: the inbound snapshot lives in hidden `~/.cache` (read by
*pikuri*, unconfined — fine), but the outbound `.ics` hand-off must stage where the
confined TB reads (snap-owned area, or a non-hidden `$HOME` dir); the two dirs
can't be shared on snap.

### Hand-off mechanics — for the egress tools

- **Compose → `mailto:` URI (built).** `thunderbird 'mailto:to@…?cc=…&bcc=…&subject=…&body=First%0ASecond'`
  opens a pre-filled compose window, percent-decoding cleanly (`%0A`→newline,
  `%20`→space), populating subject + cc + **bcc**, reusing the running
  instance. Chosen over `-compose` after `body='A%0AB'` rendered the literal
  `A%0AB` — but that is `-compose`'s single-quoted *raw literal*; a bare or
  `"…"` value is percent-decoded, and `body=A%0AB` is two lines (Thunderbird
  160, the compose window's `GetArgs`, testbed 2026-11-23). Because the transport is a URI, every field
  value must be percent-encoded so an attacker-authored body can't smuggle a
  hidden `&bcc=` — see {Pikuri::Thunderbird::MailtoUri}. pikuri launches it
  detached (`setsid --fork`) so the agent's exit-sweep can't SIGTERM the user's
  Thunderbird, and so a not-yet-running Thunderbird doesn't block the tool on
  the GUI.
- **Create event → `.ics` import (built).** `thunderbird <path.ics>` opens TB's
  "Import Calendar file" wizard as a new tab (running-instance reuse): a 4-step
  flow ending in **Confirm**, with a **target-calendar picker** at step 3.
  **No silent import** — Cancel leaves nothing behind. So TB's UI owns the
  commit *and* the human picks local-vs-CalDAV (i.e. no-egress-vs-egress). The
  `.ics` is built by {Pikuri::Thunderbird::IcsEvent} (RFC-5545 field escaping is
  the injection defense), staged in {Pikuri::Thunderbird::Profile#outbox_dir}
  (confined-readable, **not** the hidden `~/.cache` snapshot dir — see § "Platform
  confinement"), and handed off by the shared {Pikuri::Thunderbird::Launcher}
  (the same detached `setsid --fork` launch compose uses).
- **An import into a CalDAV calendar can still mail invitations — the server's.** The
  wizard's commit is `CalendarFileImporter.startImport`: one `addItem` per item, a plain PUT,
  no iTIP from Thunderbird. But an RFC 6638 `calendar-auto-schedule` server schedules *on the
  PUT* when the `ORGANIZER` is the calendar's owner: Cyrus mailed an outside `ATTENDEE` an
  iMIP `REQUEST`, put a same-server attendee's invitation into their scheduling Inbox *and*
  their calendar, and mailed a `CANCEL` on DELETE. Two shapes stop it: `SCHEDULE-AGENT=CLIENT`
  on an `ATTENDEE` (RFC 6638 §7.1) stops all three for that attendee, and an event with no
  `ORGANIZER` isn't a scheduling object at all. Thunderbird's import keeps the parameter in
  its PUT and adds no `ORGANIZER`. **A later edit in Thunderbird's event dialog strips the
  mark:** its Save calls `cal.itip.adaptScheduleAgent`, which on an auto-scheduling calendar
  whose iMIP identity is the organizer (and `forceEmailScheduling` off, the default) deletes
  `SCHEDULE-AGENT=CLIENT` from every attendee, so the server then mails each one a *first*
  `REQUEST`. Import never calls it. The wizard selects the first event and shows its details,
  attendees included.
  A rootless Cyrus 3.12 beside the testbed, Thunderbird 160, 2026-11-21; the import ran the
  wizard's own two calls over Marionette, and the dialog's Save was replicated, not clicked.
  Not seen: Sabre (Nextcloud, Baikal), iCloud, Google — Google's the likeliest to ignore it.
  Why the tool carries no attendees: `D_no_calendar_attendees`.

- **Reply → a staged draft `.eml` (built).** {Pikuri::Thunderbird::ReplyDraft}
  writes one text/plain part marked `X-Unsent: 1`, staged as the `.ics` is
  ({Pikuri::Thunderbird::Profile#stage}); `thunderbird <path.eml>` opens it as
  a draft (compose type 9). Measured against the alternatives (Thunderbird
  161, testbed, 2026-11-27, a real Send Later as ground truth):
  - A `mailto:` threads (`References=` + `In-Reply-To=`; Thunderbird appends
    the latter without deduplicating), but opens from the **default identity**
    whatever account the mail reached, ignoring `from=` and the selected
    folder, so a reply would reveal the other address. And it composes HTML
    when the identity does (the default), so Send's plain-text downgrade
    space-stuffs each `> ` line into literal text and re-wraps a long one
    without its `> `.
  - `-compose` takes `preselectid=` / `from=` but has no threading key, and
    `-compose "type=1,originalMsgURI=…"`, Thunderbird's own reply, drops
    `body=` and `message=`: it can't carry the model's text (160).
  - The draft opens from the identity its `From` names, keeps `References`
    (Send derives `In-Reply-To` from its last entry), and opens in the
    **plain-text editor** whatever the identity's default, which turns the
    `> ` lines into a quote block: they go out as real quote lines.
  - Thunderbird reads the file once, at open, and never writes or deletes it;
    Send still works after it is gone, so reap-at-exit holds.

All are the human-gated hand-off shape the no-send seam requires: pikuri
opens a window, the human reviews and commits.

Re-confirmed on Thunderbird 159 under Xvfb (testbed, 2026-11-13):
{Pikuri::Thunderbird::Launcher}'s `setsid --fork thunderbird mailto:…` remoted into the running instance and
opened a compose window with From, To, Subject and the multi-line body intact;
an `.ics` path opened the import wizard. No second instance started. On 161
(2026-11-27) a reply's staged `.eml` did the same, opening as a draft from the
identity its `From` names, its quote shown as one.

### Files never touched

The guarantee is an **allowlist, not a blocklist**: the backends open only
`global-messages-db.sqlite` and `calendar-data/*.sqlite` (plus their snapshot
copies), discovery reads `profiles.ini`, `compatibility.ini` and `prefs.js` (its `mail.server.*` and
`mailnews.database.global.indexer.enabled` lines only — passwords live in
`logins.json`, not there), and the attachment reader and the reply read its
account graph — the `mail.server.*`, `mail.account.*`, `mail.identity.*` and
`mail.accountmanager.defaultaccount` lines ({Pikuri::Thunderbird::Accounts}) —
and the mbox files under `ImapMail/` and `Mail/`. Nothing else in
the profile directory is ever opened, and outside it only the default preferences: the program's
own `defaults/pref/*.js` and an admin's under `/etc/thunderbird/` — so no enumeration of what-to-avoid is load-bearing,
and a wrong name below changes nothing.

For orientation, the profile dir (the same dir as the Gloda file) also holds
the credential/secret stores pikuri stays clear of: the NSS key/cert databases
`key4.db` + `cert9.db`, saved passwords `logins.json` + `logins-backup.json`,
and Thunderbird's OpenPGP key material (including
`encrypted-openpgp-passphrase.txt`). These names are **recalled from the
Firefox/Thunderbird profile layout, not probe-confirmed and not exhaustive**
(verify against a real profile if it ever matters — but it doesn't, given the
allowlist). Browser/telemetry cruft (`places.sqlite`, `cookies.sqlite`,
`favicons.sqlite`, `storage/`, `datareporting/`, …) is likewise untouched.

## The testbed: a real Thunderbird with no real mail (dev only)

`dev/testbed/` builds the profile this gem is tested against on the dev VM, and drives a running Thunderbird for live tests. Why it exists and why it is shaped
so: `D_thunderbird_testbed`. The scripts' headers say how to run them; this is the picture
across them.

**Setting up the dev VM.** Ubuntu packages only, plus the Thunderbird snap Ubuntu ships:

```
sudo snap install thunderbird
sudo apt install xvfb ffmpeg libreoffice dovecot-imapd
sudo systemctl disable --now dovecot.service dovecot.socket
```

`xvfb` and `ffmpeg` serve `session --display` and its screenshot; LibreOffice renders the demo
documents (`dev/demo-home/`); dovecot is the IMAP server below. Ubuntu's package enables and
starts the system dovecot on install, listening on 143 and 993 on every interface; the testbed
never uses it (it runs its own), hence the `disable --now`, which stops it, keeps it off at
boot, and stops socket activation from waking it. `ss -ltn | grep -E ':(143|993)\b'` printing
nothing confirms it.

**We write the inputs, Thunderbird writes its stores.** The builder writes only what
Thunderbird reads as input — `user.js`, mbox files, an `.ics`, and the mail an IMAP server
serves — and a real headless Thunderbird builds `prefs.js`, the IMAP offline store, the `.msf`
summaries, Gloda and `calendar-data/cache.sqlite` from them. Alex's account is IMAP
(`alex@novak.example`, the login an address as on Gmail, so its folder URIs carry `%40`),
synced from a dovecot on loopback into `ImapMail/127.0.0.1/`; it is not Local Folders, which has
no identity, so Gloda would have no "me", no Sent folder and no correspondence graph. Local
Folders holds an `Archive` (CI mail older than 90 days), so `Mail/` is a real store too. Every
domain is RFC 2606-reserved, so a Send clicked by mistake fails.

A second account, Alex's personal `alex.novak@kotiposti.example`, sits on the same dovecot (a
`mail.yml` scene's `account:`). Its `user.js` names no store directory, so Thunderbird picks
one, as for an account added in its wizard: the name taken, it inserts `-1` before what it reads
as an extension, `ImapMail/127.0.0-1.1/` (`imap.gmail-1.com` for a second Gmail), recorded only
in `prefs.js`. It picks so only when the first account's directory exists, as on a real install
it long has; on a fresh profile neither did, and both accounts got `127.0.0.1/`, so the builder
creates that one, empty.

**Gmail's folder shape, without Gmail.** Dovecot nests folders with `/` and serves
`[Gmail]/All Mail` (`\All`) and `[Gmail]/Starred` (`\Flagged`) under a non-selectable `[Gmail]`;
a `mail.yml` scene filed in two folders is two copies with one Message-ID, as a Gmail label
makes. All Mail is synced headers-only, as many keep it, so the testbed holds a message whose
read prefers its downloaded copy (INBOX's, or Starred's), one with no body at all, and an mbox
at `ImapMail/127.0.0.1/[Gmail].sbd/Starred`.

**"Not stored on this computer"** is a scene too (`dropped: true`): after the index, the
build deletes its copy through the store's own `folder.msgStore.deleteMessages`, which sets the
expunged bit in its mbox's `X-Mozilla-Status`. Gloda listens to folders, not to the store, so it
keeps the row and its text, and the attachment read finds no live copy. After the quit the
builder checks the bit landed. Editing the mbox itself would break the rule above.

**The IMAP server: a rootless dovecot, up only during a build** (`builder/dovecot.rb`). An IMAP
folder's `.msf` and its UIDs come from the server's replies, so the mail has to be downloaded
for real (why a real server: `D_thunderbird_testbed`). Dovecot 2.4 (Ubuntu's; most guides online
are 2.3 syntax) runs as the caller with `chroot =` on the login service, only the plain `imap`
listener (port 10143, fixed because it is in `user.js` and so in the cache key), a static
passdb whose password Thunderbird gets over Marionette, and every file in one fresh `/tmp`
directory, since a socket path over 108 bytes fails. It serves **Maildir**, not mbox: its mbox
driver rewrites the file to add `X-UID`, which failed on the CRLF mbox ("Sync failed for mbox"),
and Thunderbird took the failed body fetch as success. A Maildir file is never rewritten, and
its mtime is the message's `INTERNALDATE`.

After the build nothing listens on 10143, so the account has `check_new_mail`,
`login_at_startup` and `autosync_offline_stores` off; a session on the cached profile opens no
connection at all (20 s under `MOZ_LOG`, 2026-11-15). Clicking an IMAP folder in a `--display`
session would try to connect and fail.

**The demo world** is the repo root's `dev/demo-home/`: one facts file (`facts.yml`) and the
demo `~/Documents` (`documents/`) rendered from it. The testbed reads both — the scene mail
(`mail.yml`) and the calendar from the same facts, the mail's attachments from those documents —
so its `build` writes `~/Documents` too, with the same `--today`; every date is an offset from
the build day. The dependency runs one way: the demo home knows nothing of Thunderbird. Seeded
noise (`builder/noise.rb`) gives search something to rank past. `mail.yml`'s comments say which
scene each message serves.

**Driving Thunderbird: Marionette.** Release Thunderbird ships Marionette, Mozilla's remote
protocol, and in *chrome context* — Mozilla's word for the application's own privileged JS — a
script can call Thunderbird's APIs (`MailServices`, Gloda, `cal.manager`).

- It needs `--marionette` and the env var `MOZ_REMOTE_ALLOW_SYSTEM_ACCESS=1`; on 159 the
  `--remote-allow-system-access` flag alone isn't enough. `marionette.port = 0` makes it pick a
  free port and write it to `<profile>/MarionetteActivePort`.
- The wire is length-prefixed JSON over TCP (`len:[0, id, "Name", {params}]`, reply
  `len:[1, id, error, result]`); `builder/marionette.rb` is the whole client. One WebDriver
  session at a time, so a client must `DeleteSession` before the next can connect.
- **The IMAP sync is driven too**, since with mail checks off nothing connects:
  `MailServices.imap.discoverAllFolders`, then per folder `setFlag(Offline)` and
  `downloadAllForOffline`, which selects the folder, syncs its headers and fetches every body;
  a headers-only folder gets `clearFlag(Offline)` (discovery sets it from the server's
  `offline_download`) and `updateFolderWithListener` instead.
  An account from `user.js` lacks the Offline flag on INBOX (the account wizard's "keep
  messages on this computer" sets it), and without it INBOX's bodies are never fetched. A sync's
  listener can hear an earlier URL end, and the step then finds the folder busy and does
  nothing, without an error: a separate `updateFolderWithListener` before the download did so,
  and so did the second account's first INBOX download, which passed a "no header lacks its
  body" check on zero headers. So each folder is synced again until it holds as many headers as
  the builder wrote there, each with its body (or, headers-only, none).
- **A dropped mbox is never picked up on its own:** with mail checks off nothing opens a
  folder, so no `.msf` appears and Gloda's sweep skips it (four minutes, zero rows). The index
  step reparses each Local Folders folder (`getDatabaseWithReparse`, which throws
  `NS_ERROR_NOT_INITIALIZED` to mean "reparse started") and then queues every folder
  (`GlodaMsgIndexer.indexFolder(folder, {force: true})`); `indexFolder` alone indexes
  nothing. Done is detected by count, not by Gloda's internals: the builder knows it wrote N
  message copies, B of them in folders with bodies, and counts a copy of the Gloda DB until it
  holds N rows, B with a body — an IMAP message Gloda reaches before its body is offline is
  indexed from its headers alone, and would count too early.
- A clean quit is a script that resolves and then dispatches
  `Services.startup.quit(eAttemptQuit)`: about two seconds, the WAL stores checkpointed, and
  open compose windows discarded without a prompt.
- A process starts as `thunderbird` and renames itself `thunderbird-bin` once the launcher
  execs the real binary; a lookup checks both names (`pgrep -x` matches the 15-character name).
  Never `pkill -f thunderbird`: it matches the agent's own shell, whose command line holds the
  word.
- `MOZ_CRASHREPORTER_DISABLE=1`, or the crash helper creates `~/Downloads/thunderbird.tmp/`.

**Hand-offs on a headless machine: Marionette first.** A plain headless session tests a
hand-off without any display. `js/handoff.js` builds the command line a remoted `thunderbird
…` would carry (`Cu.createCommandLine(args, null, STATE_REMOTE_EXPLICIT)`) and hands it to
Thunderbird's own `MessengerContentHandler#handle`, the code a `mailto:`, a `-compose "…"`
or an `.eml` path reaches; `js/compose-windows.js` reads each window back as Thunderbird
parsed it (recipients, `References`, attachments, body); `js/outgoing-mime.js` has
Thunderbird's own `MimeMessage` write what Send would emit into a temp file and deletes it,
so threading headers are checked with nothing sent and no folder written;
`js/close-windows.js` clears the windows, which stack, before the next one.
`outgoing-mime.js` follows Send's own path for both editor kinds and matched a
real **Send Later** byte for byte: the compose window's `SendMessageLater()`
writes the real message into Local Folders' Outbox mbox, nothing goes over the
network, and `build` restores the profile afterwards — the ground truth when the
two might differ. What this skips is
pikuri's own `setsid thunderbird …` launch remoting into the instance (testbed, 2026-11-23,
Thunderbird 160).

- A hand-off file goes in {Pikuri::Thunderbird::Profile#outbox_dir}: snap Thunderbird has a
  private `/tmp`, so a file under the agent's `/tmp` is "not found".
- A missing file raises a modal alert. Over a compose window it stays, and `handoff.js` lists
  it; over the main window Marionette dismisses it itself, `handoff.js` resolves `null`, and
  the next `session js` fails once with "unexpected alert open".

**Hand-offs on a display.** A session started with `--display` runs on its own Xvfb and
accepts remote commands, so `DISPLAY=:N` on the agent's side makes pikuri's real launch land in
it (§ Hand-off mechanics); `session screenshot` grabs the screen (`ffmpeg -f x11grab`). There is
no window manager, so windows stack; clicking goes through Marionette, not the screen.

**`--display` on a VM with a desktop session needs `DISABLE_WAYLAND=1`.** The snap's launcher
(the `gnome-46-2404` runtime's `command-chain/desktop-launch`) exports `GDK_BACKEND=wayland`
whenever the session's Wayland socket exists, `$XDG_RUNTIME_DIR/../wayland-0` or
`$WAYLAND_DISPLAY`'s, whatever `DISPLAY` says and over a `GDK_BACKEND` the caller set. A dev VM
whose console runs a GNOME session has that socket even when the shell is an SSH one with no
`WAYLAND_DISPLAY`, so Thunderbird on the session's Xvfb exits at once with "Error: cannot open
display: :99", and `session start` reports "Thunderbird exited early". The launcher skips its
check when `DISABLE_WAYLAND` is non-empty, so `DISABLE_WAYLAND=1 dev/testbed/session start
--display` comes up. A hand-off's `thunderbird <arg>` goes through the same launcher: without the
variable it fails the same way and nothing opens, so the agent's side needs
`DISABLE_WAYLAND=1` beside `DISPLAY=:N` (Thunderbird 160, snap revision 1333, 2026-11-23). A
headless session and the build open no display, so they're unaffected.

**A quiet first run.** `user.js` carries the network prefs from Marionette's own
`RecommendedPreferences.sys.mjs` (inside Thunderbird's `omni.ja`, under
`chrome/remote/content/shared/`), among them `services.settings.server =
"data:,#remote-settings-dummy/v1"`, which stops the remote-settings fetch a plain first run
makes. `strace` can't follow into a snap without root (snap-confine is setuid), so the check is
Mozilla's logging: `MOZ_LOG="nsHostResolver:5,nsSocketTransport:5,nsHttp:3"
MOZ_LOG_FILE=~/snap/thunderbird/common/moz.log dev/testbed/build --rebuild` showed no
DNS lookup and no HTTP channel, only Marionette's loopback socket and, since the IMAP account,
dovecot's `127.0.0.1:10143` (2026-11-15, 159). Re-run it after a Thunderbird upgrade; a fetch on
a later timer would slip past a build that lasts seconds.

**Byte-stable inputs, so the cache hits.** The indexed profile is tarred under
`Paths.cache/thunderbird-testbed/`, keyed by Thunderbird's version and a digest of every input.
That needs inputs that repeat: the `mail` gem's random multipart boundaries are replaced by ones
derived from the Message-ID, zips get fixed times, and LibreOffice output (which stamps a fresh
date and ID into every PDF) is cached by source digest, under `Paths.cache/demo-home/` so the
demo home's own build reuses it. Measured on 159: 201 message copies sync and index in
~9 s, a cached build takes 2 s.

**The guard.** Every demo directory carries a `.pikuri-demo` marker. The build refuses while
any root holds an unmarked profile, or while Thunderbird runs, and checks the demo home's
own guard (`~/Documents` non-empty and unmarked) before writing anything; it never deletes
anything unmarked and never stops a Thunderbird it didn't start.

**Not covered:** Gmail's own IMAP extension, `X-GM-EXT-1`, and so Thunderbird's Gmail-only
paths (one offline body shared across labels). Dovecot can't stand in: advertising the
capability (`imap_capability`) would make Thunderbird fetch `X-GM-MSGID`/`X-GM-LABELS`, which
dovecot answers with BAD.
