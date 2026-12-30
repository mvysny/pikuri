# thunderbird_desktop: a gem of its own for everything that knows Thunderbird

Status: **being built, in <https://github.com/mvysny/thunderbird_desktop>** (2026-12-30); § "Order of
work" says how far it is. Agreed: the name, the
scope, that the gem knows nothing of LLMs, that it owns the documentation of Thunderbird's behaviour,
that it says which Thunderbird versions it supports and tests, and that Fedora is its development
machine and its CI's base. The API and the test matrix below are proposals. Every `Q_` is open.

## Why

Working with Thunderbird's files is a job of its own, with its own steady supply of surprises: Fedora
ships the search switched off, its admin defaults load after the program's own, the profile moved to
`~/.config`, Gloda calls the inbox "Posteingang". Each one is a fact about Thunderbird, and each was
a pikuri commit, a CHANGELOG line and a paragraph in pikuri's docs. The testing it needs, many
Thunderbirds from many packagers, has nothing to do with agents either.

- **pikuri gets simpler.** More than half of pikuri-thunderbird's `lib/` leaves: some 1,500 lines of
  code of 2,700, comments not counted. What stays is about the model and the human: tools, the
  trifecta, the guard on what a draft may hold.
- **There is a second user already.** Puri's setup checks and outbox use `Profile` and
  `DatabaseSnapshot` directly, its hand-offs use the draft builders, and it opens a snapshot by hand to
  see whether the index is empty.
- **A fix ships without a pikuri release**, as long as it changes no API. A new capability still
  needs both.

What it costs: a second repo and release, and whoever reads "only the code you run"
(`D_read_what_you_run`) now reads some of it elsewhere. The lines leave pikuri's count, not the
reader's evening, so pikuri's docs must keep naming the gem as part of what you read.

## The line between the two

**The gem states facts about Thunderbird; pikuri decides what to do about them.** Junk shows it:

- Gem: Thunderbird leaves Junk and Trash out of its index by default; the user can include a folder
  in its Properties; this search left out these folders.
- pikuri: never advise including spam, since hostile mail collects there; tell the user how to
  include Trash.

| Goes to the gem | Stays in pikuri-thunderbird |
|---|---|
| `Profile`: discovery, survey, the search setting | every tool, `Extension`, `prompts/`, the trifecta legs |
| `DatabaseSnapshot`, `Gloda`, `Gloda::Mail`, `Gloda::Contacts` | the wording of errors, notes and listings |
| `Accounts`, `MailFolder`, `UnsearchedTrash` | `ComposeGuard` |
| `MessageStore`, walking a MIME tree to an attachment | extracting text from an attachment (`Pikuri::Extractor`) |
| `ForwardedMail`: the walk and the numbering | rendering a forward, its HTML body included |
| `Calendar`, `Recurrence`, `IcalLine` | `DateHelpers`: parsing the model's dates, and labels |
| `MailtoUri`, `ReplyDraft`, `IcsEvent`, `Outbox`, `Launcher` | `Handoff`: where a draft goes, which a host may replace |

**Opening a draft is the gem's too.** Which folder a snap can read, that a reply through `mailto:` leaves
from the wrong address, how a Flatpak is started: facts about Thunderbird, and tested on many of them
like the rest. Reading and drafting are separate objects, and only `Outbox` writes a file.

### The gem's contract

pikuri's promises will rest on these, so the gem states and tests them:

- **It never sends or imports, and never changes Thunderbird's own data.** It opens a window, and the
  user does the rest. It reads an allowlist of files in the profile, Thunderbird's default preferences
  in its program folder and in `/etc/thunderbird`; it writes to the cache folder its caller names, and
  a draft's file to a folder of its own that Thunderbird can read (`Outbox`).
- **It never drives a running Thunderbird.** Marionette, its remote control, is for the testbed alone: a
  user's Thunderbird would have to be started with it, any program on the machine could then read and
  send mail through the port, and it can skip the click that makes a draft safe.
- **No network.** No IMAP, SMTP or CalDAV. `require 'mail'` loads Net::SMTP, and nothing calls it.
- **Its log carries no content**: no query, address, subject or body.
- **Mail is hostile input.** It returns what the sender wrote, unsanitized, and says so.

## The API

The same capabilities as the tools, but data where a tool returns text. Today
`MailSearch.run_search` resolves the folder, tells an empty index from no match and lists the folders
left out, all of it as strings for the model. Unless that becomes data, a fix there still needs both
repos.

A sketch:

```ruby
profile = ThunderbirdDesktop::Profile.discover        # nil: no Thunderbird; raises AmbiguousProfile
reader  = ThunderbirdDesktop.open(profile:, cache_dir:)

reader.health
# => Health(profile:, thunderbird_version: '162.0', search_setting: :on | :off | :unknown,
#           index: :absent | :empty | :present, messages: 1204, newest: Time, schemas: {...})

page = reader.mail.search(query: 'invoice', from: nil, to: nil, subject: nil,
                          after: Time, before: Time, folder: 'Posteingang', limit: 15)
page.hits               # => [Hit(id:, date:, from:, to:, subject:, folder:, snippet:), ...]
page.more?              # => true
page.excluded_folders   # => [Folder, ...] that the name matched, but Thunderbird doesn't index
page.unsearched_trash   # => ["alex@novak.example"]

reader.mail.folders                      # => [Folder(account:, path:, also:, role:, messages:, searched:)]
reader.mail.read(id)                     # => Message, or nil
reader.mail.raw(id)                      # => the stored bytes, for a reply's threading headers
reader.mail.attachment(id, '2.1')        # => Attachment(name:, content_type:, bytes:)

reader.contacts.resolve('jon', limit: 5)
reader.contacts.domains_sent_to(['acme.com'])   # nil: no sent mail indexed
reader.identities_for(folder_uris)              # who a reply is from

reader.calendar.search(query:, after:, before:, recurring:, limit:)
reader.calendar.read(event_id)
reader.close

drafts = ThunderbirdDesktop::Drafts.new(profile:, outbox: 'pikuri-outbox')
drafts.mail(to:, cc:, bcc:, subject:, body:)
drafts.reply(from:, to:, cc:, subject:, thread:, body:)
drafts.event(title:, start:, finish:, all_day:, location:, description:)
drafts.close                                    # deletes the files it staged
```

- **Values are `Data`, not hashes**, so a renamed field fails loudly in pikuri.
- **Every error is a `ThunderbirdDesktop::Error`**: `AmbiguousProfile`, `Busy` (today's `TornError`),
  `EmptyIndex`, `UnknownFolder` and `FolderNotIndexed` (both carrying the folders), `NotDownloaded`,
  `UnsupportedSchema`. Each has a plain message; pikuri writes its own for the model.
- **`EmptyIndex` is an error, not an empty page**: "nothing found" there would claim something about
  mail nobody could see.
- **`health` is cheap.** It never builds the full-text index, the reason Puri avoids `Gloda` for its
  check today.
- **Safe to share between threads**, as `Gloda` and `Calendar` are now: each locks.
- **The caller owns the lifetime.** `close` ends the connections, `delete_snapshot` the copies on disk:
  two calls, since a co-owner may still be served from a copy while Thunderbird is busy. pikuri
  registers the second with `Finalizers`.

## Supported versions

The gem's README carries the table, and the test matrix fills it: what isn't tested isn't called
supported. Two kinds of version matter:

- **The Thunderbird version.** On 2026-12-30 the latest is 162.0 and the latest ESR 153.9.0
  (Mozilla's `product-details`).
- **The version of each store**, which decides whether we can read it. A profile has no single
  one: Gloda has `user_version` (30 when probed) and the calendar has
  `cal_calendar_schema_version` (23). `compatibility.ini` tells which Thunderbird last used the
  profile.

So the table reads: Thunderbird, package, Gloda schema, calendar schema, the date tested. A schema
the gem doesn't know is where a new Thunderbird would break it silently; today it would surface as a
raw `SQLite3::SQLException`.

## The documentation

Done: the gem's `design/thunderbird.md` holds what was the second half of
`pikuri-thunderbird/design/architecture.md`, and its README a first "Why is my mail not found?". pikuri
keeps the threat model, and what it makes of those facts.

Two layers: a user's page ("why is my mail not found?"), and the reference with its provenance, each
fact with the version and date it was measured on.

Decisions that move or split: `D_thunderbird_testbed` (splits), `D_thunderbird_attachment_bytes`,
`D_recurrence_expansion`, `D_gloda_locks_mcp_does_not` (its Gloda half), `D_mail_folder_names`
(splits), `D_attachment_path_handle` (splits).

## The testbed

Two questions, better tested apart:

1. **Can we read what this version writes?** Depends on the version. One build per version is enough.
2. **Do we find the profile, and know whether its search is on?** Depends on the packager: roots,
   `profiles.ini`, default preferences, confinement. A first start and a look is enough; it needs no
   mail.

**Fedora is the base**, for development and CI: Thunderbird from its own package, no VM. Fedora 45 has
all the testbed needs (checked 2026-12-30): `thunderbird` 162.0 in updates, the latest there is, and
156.0 in the release repo; `dovecot` 2.4.5, whose 2.4 config syntax the testbed already writes; `Xvfb`
and `ffmpeg-free`. It is also the harsher default, with the search off and `/etc/thunderbird` read
last. Two things follow:

- **CI is a `fedora` container on GitHub's Ubuntu runner**, as GitHub has no Fedora runner;
  `dnf install thunderbird` there is the real package.
- **The build must run in a scratch home.** Today it assumes a VM with no Thunderbird data, and its
  guard refuses beside a real profile, which a developer's own Fedora has. A scratch `HOME` keeps it
  away from that profile altogether, as the by-hand Fedora checks did.

The other packages are extra rows, run less often:

| Package | Version it brings | Where it could run | State |
|---|---|---|---|
| Fedora's rpm | latest: 162.0 on Fedora 45 | natively; in CI, a container | the base; so far tried by hand, in scratch profiles |
| Snap | Ubuntu's channel | a VM; perhaps a GitHub runner, itself a VM | today's testbed |
| Debian's deb | to look up | podman | never tried |
| Flatpak, monthly: `org.mozilla.thunderbird` | latest | a VM; bubblewrap inside podman is doubtful | never tried |
| Flatpak, ESR: `org.mozilla.thunderbird_esr` | latest ESR | same | never tried |
| Flatpak, old id: `org.mozilla.Thunderbird` | end of life, replaced by the ESR one | same | a profile may be left behind |

Where these run is a guess until tried. Beyond packages, cases to grow into: a second account on one
host, a localized Thunderbird, a renamed folder, headers-only folders, a dropped offline copy, an
upgrade from the ESR to the latest on one profile, a profile open while we read it.

**What moves.** The engine goes to the gem's repo, for development only and not in the packaged gem:
dovecot, the indexer, Marionette, the session, the profile guard, `user_js`. So do the odd mails of
other clients (`outlook.eml`, `apple-mail.eml`, `edge-leaves.eml`), and it gets a small mailbox of its
own. The hand-off scripts go too. Alex's world stays: `mail.yml` is written against `dev/demo-home`'s
facts and the book's transcripts. pikuri's `dev/testbed/build` then needs a checkout of the gem's repo
beside its own.

### Flatpak needs more than a new root

- **Discovery:** the profile is somewhere under `~/.var/app/<id>/`; the exact folder is to be
  measured, for each of the three ids. The change of id leaves old profiles behind, so "two roots with
  mail accounts" would come up more often than after the move from apt to snap.
- **The search setting:** the program's folder named in `compatibility.ini` is a path inside the
  sandbox, so `:unknown` unless mapped to the host's.
- **Opening a draft:** there is no `thunderbird` on the `PATH`, and a draft must lie where the sandbox can
  read it: `Launcher` and `Outbox` each need a Flatpak case. Reading can ship first, with the outbound
  tools left out for a Flatpak profile.

## Order of work

1. **The split.** Done: the classes, their specs and the reference doc live in the gem, which depends on
   nothing of pikuri's; pikuri takes it from its git master. `Launcher` no longer waits for a Thunderbird
   it had to start.
2. **The API above.** To do: `Data` for the hashes; the page a search returns, with the folder looked up
   in the gem; `EmptyIndex` and the other typed errors (`Gloda::UnsupportedSchema` is there); the walk to
   an attachment, still in `MailAttachmentRead`; `ThunderbirdDesktop.open` with `health`; `Drafts`.
   RBS signatures and rubocop, as in the other gems, fit here.
3. **The testbed on Fedora**, natively and in CI, against the latest; then the latest ESR; then the
   other packages. There is a first piece: `rake live` starts the installed Thunderbird for the first time
   in a throwaway home, on every push in a Fedora container, and reads its profile, search setting and
   empty index. Mail, contacts and calendars from a real Thunderbird are still only pikuri's testbed's,
   on Ubuntu's snap.
4. **Release it, and switch Puri over.** Puri runs on pikuri's git master and uses
   `Pikuri::Thunderbird::Profile` and its `#stage`, `DatabaseSnapshot`, `Accounts::Identity`, `MailtoUri`,
   `ReplyDraft` and `IcsEvent`, all renamed: it breaks on its next update of pikuri. **pikuri-thunderbird
   can't be released before the gem is**, as it depends on it.
5. **Flatpak**, the first new capability, built in the gem alone.

`thunderbird-forward.md` waits for step 2, as both change how a stored message is read; its draft builder
then belongs in the gem, and its tool in pikuri.

## Open questions

- `Q_unknown_schema`: refuse, or try? Lean: warn and go on when the number is new but the columns we
  use are there; raise `UnsupportedSchema` when one is missing. Refusing on the number alone would
  switch mail off for every user the day Thunderbird bumps it.
- `Q_support_window`: only the latest and the latest ESR, or the previous ESR too while Mozilla still
  updates it? It did both when 153 came out, beside 140.13.
- `Q_mozilla_builds`: may the matrix run Mozilla's own tarballs in podman? The easiest way to any
  version, but a download from outside a distro's repo.
- `Q_esr_source`: Fedora packages the latest only, so where does the ESR come from? Debian's package in
  a container, the ESR Flatpak, or Mozilla's tarball (`Q_mozilla_builds`).
- `Q_ci`: Fedora with the latest runs on every push; which rows run nightly, which only by hand? A
  nightly run on Fedora's updates, and perhaps on Rawhide, is what would find the next surprise before
  a user does.
- `Q_folder_note`: is `unsearched_trash` on every page right, or should the caller ask for it? It
  reads `prefs.js` on each search.
- `Q_version_pin`: pikuri's gems release in lockstep; this one has its own version. Lean: `~> 0.x`,
  so that fixes reach users without a pikuri release, the point of the split.
- `Q_bundler_env`: `Pikuri::BundlerEnv` had one user, the `Launcher`, which now has its own; pikuri-core
  could lose it, unless pikuri-workshop uses it.
