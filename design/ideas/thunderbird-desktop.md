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

1. **Before the next release:** the gem must be on RubyGems, and the `Gemfile` line that takes it from git
   goes. pikuri-thunderbird can't be released before.
2. **Puri**, on pikuri's git master, breaks on its next update: it uses `Profile` and its `#stage`,
   `DatabaseSnapshot`, `Accounts::Identity`, `MailtoUri`, `ReplyDraft` and `IcsEvent` by their old names, and
   a `Handoff` with `launcher:`, now `drafts:`. Its
   `Gemfile` needs the gem's git line too, as pikuri's repo no longer holds it.
3. **What pikuri still needs of the gem that isn't public:** whether a body was cut (`MailRead` compares it
   with `Gloda::PART_CAP`), and a forwarded mail taken apart (`ForwardedMail.parse`).
4. **To hand over to the gem:**
   - A spec: whose Trash a search names, with Junk, an empty Local Folders Trash and a removed account left out.
     `tools_spec.rb` holds it until then.
   - From the dropped testbed (`git show babeb47e:pikuri-thunderbird/design/architecture.md`, § The testbed),
     what its docs lack: `DISABLE_WAYLAND=1` for a run on Xvfb, hand-offs tested over Marionette with
     `STATE_REMOTE_EXPLICIT`, the store folder that a second account on one host gets, Send Later as the
     ground truth of what Send writes.
   - The entries of `decisions.md` about Thunderbird itself, with what they explain:
     `D_thunderbird_attachment_bytes`, `D_recurrence_expansion`, and parts of `D_mail_folder_names`,
     `D_attachment_path_handle` and `D_gloda_locks_mcp_does_not`.
5. **Say that the gem is part of what you read** (`D_read_what_you_run`): the lines left pikuri's count, not the
   reader's evening.

`thunderbird-forward.md` no longer waits: the gem's API for reading a stored message is there. Its draft
builder belongs in the gem, its tool here.

## Open

- `Q_bundler_env`: `Pikuri::BundlerEnv` had one user here, the `Launcher`, which now has its own. pikuri-core
  could lose it, unless pikuri-workshop uses it. It also shares the flaw the `Launcher` had: a variable the
  program sets after it started, `HOME` say, is put back for the child.
