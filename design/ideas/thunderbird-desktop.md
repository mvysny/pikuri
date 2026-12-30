# Finish the move to thunderbird_desktop

Status: **the split is done (2026-12-30).** What knows Thunderbird lives in
[thunderbird_desktop](https://github.com/mvysny/thunderbird_desktop), which pikuri-thunderbird takes from
its master. How that gem goes on (its API, its testbed, the ESR, Flatpak, its first release) is in its own
`design/ideas/`. This file is what is left to do here.

## The line between the two

**The gem states facts about Thunderbird; pikuri decides what to do about them.** Junk shows it: the gem
says that Thunderbird leaves Junk and Trash out of its index, and which folders a search left out; pikuri
never advises including spam, since hostile mail collects there, and tells the user how to include Trash.

The gem's promises carry pikuri's: it never sends, imports or changes Thunderbird's data, never touches the
network, never logs content, and never drives a running Thunderbird over Marionette, which could skip the
click that makes a draft safe.

## To do here

1. **Follow the gem's API** as it changes hashes to values and strings to data. Then `MailSearch` only words
   a result, `MailAttachmentRead` no longer walks MIME, and `Handoff` opens a draft in one call.
2. **Before the next release:** the gem must be on RubyGems, and the `Gemfile` line that takes it from git
   goes. pikuri-thunderbird can't be released before.
3. **Puri**, on pikuri's git master, breaks on its next update: it uses `Profile` and its `#stage`,
   `DatabaseSnapshot`, `Accounts::Identity`, `MailtoUri`, `ReplyDraft` and `IcsEvent` by their old names. Its
   `Gemfile` needs the gem's git line too, as pikuri's repo no longer holds it.
4. **The testbed.** Its engine moves to the gem, its world (`mail.yml`, `dev/demo-home`) stays, and `build`
   runs the engine from a checkout beside this one. Not run since the split: `compare-forwards` and
   `builder/target.rb` were changed for it, untried.
5. **The entries of `decisions.md`** about Thunderbird itself move with what they explain:
   `D_thunderbird_attachment_bytes`, `D_recurrence_expansion`, and parts of `D_thunderbird_testbed`,
   `D_mail_folder_names`, `D_attachment_path_handle` and `D_gloda_locks_mcp_does_not`.
6. **Say that the gem is part of what you read** (`D_read_what_you_run`): the lines left pikuri's count, not the
   reader's evening.

`thunderbird-forward.md` waits for the gem's API, which changes how a stored message is read. Its draft
builder then belongs in the gem, its tool here.

## Open

- `Q_bundler_env`: `Pikuri::BundlerEnv` had one user here, the `Launcher`, which now has its own. pikuri-core
  could lose it, unless pikuri-workshop uses it. It also shares the flaw the `Launcher` had: a variable the
  program sets after it started, `HOME` say, is put back for the child.
