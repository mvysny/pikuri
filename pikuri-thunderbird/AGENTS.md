# pikuri-thunderbird — AGENTS.md

Local Thunderbird mail and calendar: read-only inbound tools over the
profile's own stores, plus opt-in outbound tools that hand a draft to Thunderbird's UI for a
human to send. Owns the no-egress posture — nothing here speaks IMAP, SMTP or CalDAV.

## Invariants

- **No egress, no send.** Reads only the local profile, through an allowlist of stores, and Thunderbird's default preferences in its program folder and `/etc/thunderbird` (never IMAP/SMTP/CalDAV), writes nothing to Thunderbird. The inbound tools are the default; the outbound tools are opt-in *human-gated hand-offs to Thunderbird's own UI*, or to the app of the user's own a host's {Pikuri::Thunderbird::Handoff} offers them in, never a send or import by pikuri. **No send tool ever ships.** See {Pikuri::Thunderbird::Extension}, `design/architecture.md`.
- **No attachment ever ships** — mail or `.ics`. A hand-off carries only fields that *render literally*, because the gate's value is that the human sees the exact bytes that leave; the one exception is a reply's threading headers, copied from the mail answered (`design/architecture.md`). Reading an attachment's text (`thunderbird_mail_attachment_read`) is inbound and doesn't touch this.

## Testing

- **On thunderbird_desktop's fakes, through its public API.** A spec opens a `Testing::FakeProfile` with the real reader (`with_reader` in `spec/spec_helper.rb`) and takes drafts in a `Testing::FakeDrafts`; it never constructs a class the gem marks `@api private`. What the fake can't do yet is asked for there, or built by hand in the fake's own files. See `D_thunderbird_testbed`.
- **What Thunderbird itself does is tested in thunderbird_desktop**, whose live specs run a real one; a doubt about that is a spec there, not here.
- **Never against a real profile.** Real mail in a session log or a transcript is a leak.

Maintenance: the root `AGENTS.md`'s rules.
