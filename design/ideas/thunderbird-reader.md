# Extract the Thunderbird reader into a gem of its own

Status: **direction agreed 2026-12-30, nothing built.** Agreed: the scope, that the gem knows
nothing of LLMs, that it owns the documentation of Thunderbird's behaviour, and that it says which
Thunderbird versions it supports and tests, and that Fedora is its development machine and its CI's
base. The API, the name and the test matrix below are
proposals. Every `Q_` is open.

## Why

Reading Thunderbird's files is a job of its own, with its own steady supply of surprises: Fedora
ships the search switched off, its admin defaults load after the program's own, the profile moved to
`~/.config`, Gloda calls the inbox "Posteingang". Each one is a fact about Thunderbird, and each was
a pikuri commit, a CHANGELOG line and a paragraph in pikuri's docs. The testing it needs, many
Thunderbirds from many packagers, has nothing to do with agents either.

- **pikuri gets simpler.** About half of pikuri-thunderbird's `lib/` leaves: some 1,300 lines of code
  of 2,700, comments not counted. What stays is about the model and the human: tools, the trifecta,
  drafts the user reviews.
- **There is a second user already.** Puri's setup checks and outbox use `Profile` and
  `DatabaseSnapshot` directly, and open a snapshot by hand to see whether the index is empty.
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
| `Profile` discovery, survey and the search setting | `Profile#stage`, `#outbox_dir`: they write |
| `DatabaseSnapshot`, `Gloda`, `Gloda::Mail`, `Gloda::Contacts` | every tool, `Extension`, `prompts/`, the trifecta legs |
| `Accounts`, `MailFolder`, `UnsearchedTrash` | the wording of errors, notes and listings |
| `MessageStore`, walking a MIME tree to an attachment | extracting text from an attachment (`Pikuri::Extractor`) |
| `ForwardedMail`'s walk and numbering | rendering a forward, its HTML body included |
| `Calendar`, `Recurrence`, `IcalLine` | `IcsEvent`, `CalendarCreate` |
| | `ComposeGuard`, `ReplyDraft`, `MailtoUri`, `Handoff`, `Launcher` |
| | `DateHelpers`: parsing the model's dates, and labels |

`sqlite3`, `ice_cube` and `tzinfo` go with the reader. `mail` ends up in both, as `ReplyDraft` and
`MailReply` use it too.

### The gem's contract

pikuri's promises will rest on these, so the gem states and tests them:

- **Reads only.** An allowlist of files in the profile, Thunderbird's default preferences in its
  program folder and in `/etc/thunderbird`. It writes only to the cache folder its caller names.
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
profile = ThunderbirdReader::Profile.discover        # nil: no Thunderbird; raises AmbiguousProfile
reader  = ThunderbirdReader.open(profile:, cache_dir:, logger:)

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
```

- **Values are `Data`, not hashes**, so a renamed field fails loudly in pikuri.
- **Every error is a `ThunderbirdReader::Error`**: `AmbiguousProfile`, `Busy` (today's `TornError`),
  `EmptyIndex`, `UnknownFolder` and `FolderNotIndexed` (both carrying the folders), `NotDownloaded`,
  `UnsupportedSchema`. Each has a plain message; pikuri writes its own for the model.
- **`EmptyIndex` is an error, not an empty page**: "nothing found" there would claim something about
  mail nobody could see.
- **`health` is cheap.** It never builds the full-text index, the reason Puri avoids `Gloda` for its
  check today.
- **Safe to share between threads**, as `Gloda` and `Calendar` are now: each locks.
- **The caller owns the lifetime.** `close` removes the snapshots; pikuri registers it with
  `Finalizers`. The `cp --reflink` that goes through `Subprocess` today needs the gem's own way of
  running it.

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

The gem owns what is now `pikuri-thunderbird/design/architecture.md` from § Discovery to § SQLite
locking, less its pikuri parts: profile roots, `profiles.ini`, the search setting and where its
default comes from, what Gloda leaves out (Junk, Trash, bodies never downloaded) and gets wrong (a
literal `undefined` after an address, long bodies cut), folder names, mbox stores, calendars kept in
memory only, locking and snapshots. pikuri keeps the threat model, the hand-offs and a link.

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
own. Alex's world stays: `mail.yml` is written against `dev/demo-home`'s facts and the book's
transcripts. So do the hand-off scripts. pikuri's `dev/testbed/build` then needs a checkout of the
gem's repo beside its own.

### Flatpak needs more than a new root

- **Discovery:** the profile is somewhere under `~/.var/app/<id>/`; the exact folder is to be
  measured, for each of the three ids. The change of id leaves old profiles behind, so "two roots with
  mail accounts" would come up more often than after the move from apt to snap.
- **The search setting:** the program's folder named in `compatibility.ini` is a path inside the
  sandbox, so `:unknown` unless mapped to the host's.
- **pikuri's hand-offs:** there is no `thunderbird` on the `PATH`, and a draft must lie where the
  sandbox can read it. That is pikuri's work, and separate: reading can ship first, with the outbound
  tools left out for a Flatpak profile.

## Order of work

1. **Split inside pikuri.** The reading half returns `Data` and typed errors, and loses
   `Pikuri::Tool`, `Paths`, `Finalizers`, `Subprocess`, `Extractor` and `logger_for`. The hardest
   step, done while today's specs and testbed still cover both halves.
2. **Move it** to the new repo with its specs and docs, still a path dependency.
3. **The testbed on Fedora**, natively and in CI, against the latest; then the latest ESR; then the
   other packages.
4. **Release it, and switch pikuri and Puri over together.** Puri runs on pikuri's git master and uses
   `Pikuri::Thunderbird::Profile`, `DatabaseSnapshot` and `Accounts::Identity`, which all get new names.
5. **Flatpak**, the first new capability, built in the gem alone.

`thunderbird-forward.md` stays in pikuri: a forward is a draft. It should wait for step 1, as both
change how a stored message is read.

## Open questions

- `Q_name`: `thunderbird_reader` and `thunderbird-reader` are both free on RubyGems (2026-12-30).
  Lean: `thunderbird_reader`, whose module is `ThunderbirdReader`. The dash would mean
  `Thunderbird::Reader`: the `thunderbird` gem (0.6.0, someone else's) likely owns that module, and
  inside `Pikuri::Thunderbird` the name would resolve to pikuri's own. Not `thunderbird-gloda`: the
  calendar isn't in Gloda, and neither are attachment bytes (mbox) or the accounts (`prefs.js`).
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
- `Q_host`: a new GitHub repo beside pikuri, with the same licence (MIT)?
