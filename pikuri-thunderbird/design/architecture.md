# pikuri-thunderbird — design & threat model

Audience: someone extending this gem or auditing its security posture.
Rationale for individual classes lives in their YARD headers; this file
covers the cross-cutting design and the threat model. The classes that know
Thunderbird are the [thunderbird_desktop](https://github.com/mvysny/thunderbird_desktop) gem's.

## What it does

Gives a pikuri agent read-only access to the user's **local** Thunderbird
data — stored mail and cached calendars — by reading Thunderbird's own
on-disk profile. It never speaks IMAP/POP3/SMTP or CalDAV itself; it reads
files Thunderbird already wrote.

- **Mail** rides Thunderbird's Gloda index (`global-messages-db.sqlite`),
  which has already MIME-decoded, HTML-stripped, and split every message
  into body / subject / attachment-names / author / recipients. pikuri
  treats it as a pre-decoded corpus. Gloda never had attachment *bytes*, so
  reading one goes to Thunderbird's offline mbox store (thunderbird_desktop's
  `design/thunderbird.md` § "Mail: mbox on disk").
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
who wants deleted mail found ticks one folder property on Trash ("folderLocations" in
thunderbird_desktop's `design/thunderbird.md`); pikuri needs no switch of its own, and recommends it for Trash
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
the live file. Instead {ThunderbirdDesktop::DatabaseSnapshot} takes a **bracketed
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
backends touch only the allowlist in thunderbird_desktop's
`design/thunderbird.md` § "Files never touched".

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
construction rather than by filtering — {ThunderbirdDesktop::MailtoUri}
*builds* an allowlist of five parameters (`to`/`cc`/`bcc`/`subject`/`body`),
so there is no `attach=` to strip, {ThunderbirdDesktop::ReplyDraft} writes a
fixed header set over one text part, and {ThunderbirdDesktop::IcsEvent} emits
no `ATTACH` property. Enforced-by-absence is fragile against a future
"improvement" — `mailto:?attach=` was a real Thunderbird feature — which is
why the invariant is written down rather than left implied by the code.

**Compose is shipped, opt-in.** `thunderbird_mail_compose`
({Pikuri::Thunderbird::MailCompose}) is wired only when a host passes
`Extension.new(allow_compose_mail: true)` — off by default, so an unopted wiring has no
egress leg *by construction*. `bin/pikuri-thunderbird` opts in (to demo the
full surface). Turning compose on re-introduces leg 3, but only as a
human-committed hand-off: the tool opens a
`mailto:` compose window ({ThunderbirdDesktop::MailtoUri} percent-encodes every
field so a body can't smuggle `&bcc=`), the body is plain-text-only (no hidden
content, no remote beacons), and a mechanical recipient guard
({Pikuri::Thunderbird::ComposeGuard}) runs first: a suspicious *body* fails
closed; suspicious/non-ASCII/punycode *recipients* are dropped for the human to
retype; a recipient domain the user has never sent mail to (per
{ThunderbirdDesktop::Gloda::Contacts#domains_sent_to}) is flagged, not blocked; and a body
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
it builds an event `.ics` ({ThunderbirdDesktop::IcsEvent} RFC-5545-escapes
every field so a description can't inject a second `VEVENT`), stages it where a
snap-confined Thunderbird can read it ({ThunderbirdDesktop::Outbox}),
and hands it to TB's import wizard, where the human picks the destination
calendar (local-vs-CalDAV = their no-egress-vs-egress choice) and confirms.
All three outbound tools hand their draft to a {Pikuri::Thunderbird::Handoff},
which by default launches Thunderbird through the shared
{ThunderbirdDesktop::Launcher}, and which a host may replace to offer the draft
elsewhere (`D_thunderbird_handoff`); each tool's rationale is in its class yardoc.

## What Thunderbird does

How the profile is found, what the search index and the calendar stores hold, what a snap can read and
what a hand-off's window does with a draft are facts about Thunderbird, kept with their versions and
dates in thunderbird_desktop's
[`design/thunderbird.md`](https://github.com/mvysny/thunderbird_desktop/blob/master/design/thunderbird.md),
along with the allowlist of files that are ever opened (§ "Files never touched"). What pikuri makes of
them:

- **No profile, no tools.** Without Thunderbird the tools aren't registered; an ambiguous install raises.
- **A frozen index is no index.** The mail and contact tools are wired only when the index exists and
  Thunderbird's search isn't known to be off ({ThunderbirdDesktop::Profile#gloda_setting}).
- **Trash is named, spam isn't advised.** A search says whose Trash it didn't cover, and how to include
  it. Thunderbird doesn't say which folder is the spam one, so that advice is worded for the model to
  tell.
- **A body cut at Gloda's 20 KB ends with a note** to open it in Thunderbird. It isn't completed from the
  mbox: a mail that long is rare, and it would cost a store scan per read.
- **The calendar tools register even with nothing cached**, and explain the empty state.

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

- A hand-off file goes in {ThunderbirdDesktop::Outbox}: snap Thunderbird has a
  private `/tmp`, so a file under the agent's `/tmp` is "not found".
- A missing file raises a modal alert. Over a compose window it stays, and `handoff.js` lists
  it; over the main window Marionette dismisses it itself, `handoff.js` resolves `null`, and
  the next `session js` fails once with "unexpected alert open".

**Hand-offs on a display.** A session started with `--display` runs on its own Xvfb and
accepts remote commands, so `DISPLAY=:N` on the agent's side makes pikuri's real launch land in
it (thunderbird_desktop's `design/thunderbird.md` § "Hand-off mechanics"); `session screenshot` grabs the screen (`ffmpeg -f x11grab`). There is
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
