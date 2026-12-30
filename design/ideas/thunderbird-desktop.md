# Finish the move to thunderbird_desktop

What knows Thunderbird lives in [thunderbird_desktop](https://github.com/mvysny/thunderbird_desktop), which
pikuri-thunderbird takes from its master. This file is what is left to do here.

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
2. **Puri**, on pikuri's git master, breaks on its next update:
   - It uses `Profile` and its `#stage`, `DatabaseSnapshot`, `Accounts::Identity`, `MailtoUri`, `ReplyDraft` and
     `IcsEvent` by their old names, and a `Handoff` with `launcher:`, now `drafts:`.
   - Its `Gemfile` needs the gem's git line too, as pikuri's repo no longer holds it.
   - Its evals (`dev/puri/eval`) run on the testbed that pikuri dropped, and its README sends people there.
3. **The entries of `decisions.md`** about Thunderbird itself go, as the gem's own `design/decisions.md` has
   them now: `D_thunderbird_attachment_bytes`, `D_recurrence_expansion`, and parts of `D_mail_folder_names`,
   `D_attachment_path_handle` and `D_gloda_locks_mcp_does_not`.
4. **Say that the gem is part of what you read** (`D_read_what_you_run`): the lines left pikuri's count, not the
   reader's evening.
5. **Fix `Pikuri::BundlerEnv`**, as the gem's `Launcher` was: a variable the program sets after it started,
   `HOME` say, is put back for the child.
