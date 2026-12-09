# A message's `extra`: the host's own data, saved with the message

Status: **idea, not built; shape agreed with the owner 2026-12-09**, in
Puri's `design/ideas/puri-web.md` (§ "A hand-off replayed"), which is its
first user. Small: one Hash carried the road `summary` already travels,
plus pikuri-conversations' `HistoryFile` in pikuri-workshop.

## The need

Puri Web, Puri's client for a phone, offers a tool's hand-off (a draft
mail, an event, a song) as a button the user taps, where Puri Desktop opens
Thunderbird or Rhythmbox at once. A saved conversation is replayed from its
pikuri `History`, and the button has to come back with it. Its URI can't be
recomputed after the fact: `thunderbird_mail_reply`'s carries the
original's Message-ID, References and the identity it reached, read from
Thunderbird's store during the call, which may have moved on since. That is
`summary`'s case exactly: "nothing can recompute one after the fact, so the
export carries it" (`Agent#track_message`; `D_tool_summary_lines`, its
"Not persisting the strings in `History`" rejection).

The host can't keep it on its own:

- **By call id**: the tool never sees its call's id, so a host's file has no
  key to file the URI under.
- **By a hash of the result's content**, as Puri's `Places::Notebook` keeps
  a place call's map: it collides here, since
  {Pikuri::Thunderbird::MailCompose} answers every draft with the same
  `CHECKLIST`.
- **By the order of events**, pairing a side channel the tool wrote with
  the `Event::ToolResult` that follows: a single-slot pairing trick around
  pikuri, the kind `D_tool_summary_lines` refused for an attachment's
  summary.

## The proposal

**`extra`, a `Hash{String => Object}` on every {Pikuri::Agent::History::Message}**,
local to pikuri like `id`, `kind` and `summary` (`D_history_local_ids`):

- **never reaches a provider**: `Message#to_ruby_llm` leaves it out;
- **JSON-able**: Strings, numbers, booleans, `nil`, and Arrays and Hashes of
  them, String keys, so a host round-trips it through its file;
- **pikuri never reads it**: no default derived, no fallback, no chrome
  renders it;
- **its keys are whoever writes them**; pikuri reserves none;
- **empty by default**, `{}`, and an empty one is not written, as a `nil`
  `summary` isn't.

**A tool writes it, through `Tool::Result#extra`** (default `{}`), and
`Agent` carries it as it carries `summary`:

- {Pikuri::Tool::Result}: a member `extra`, default `{}`; `Result.error`
  sets none.
- `Agent`'s `after_tool_result`: takes `result.extra` when `result` is a
  `Tool::Result` (`summarize_tool_result`'s test), into `@pending_tool_call`
  and `track_message(msg, extra:)`, so `@message_meta` holds it.
- {Pikuri::Agent::Event::ToolResult}: a member `extra`, so a host draws from
  the same value live as on replay; the dangling-call repair emits `{}`.
- `Agent#export_history`: `History::Message.from_ruby_llm(…, extra:)`.
  `Agent#restore_history`: `track_message(…, extra: m.extra)`, so a resumed
  conversation exports it again.
- pikuri-workshop's `Pikuri::Conversations::HistoryFile`: `message_to_h`
  writes `'extra'` unless empty; `message_from_h` reads it back, an Error
  unless a Hash with String keys, as its other fields are checked on the
  way in. In lockstep with the core change, through the workshop's pin.

**Every message carries it; only a tool result fills it, for now.** The
uniform field costs nothing, and the only writer is the one Puri's hand-off
needs (`Q_user_extra`).

**Puri's use:** `extra['handoff']`, the URI and never its title, which Puri
words from the URI live and on replay, so a hand-edited `history.json`
can't put a false title on a button. Puri's place maps could later move
onto their tool message too, off `Notebook`'s content-hash key.

## The rules a writer obeys

For `Tool::Result`'s doc comment, beside the two rules a summary obeys:

- **Code, never model output**: filled from what the tool checked, never
  from the model's text or a substring of `content`, as a summary is.
- **Not for the model**: what the model must see goes in `content`.
- **Small**: it is saved with every export; bytes belong in `content` or
  `attachments`.

## Why not

- **A typed `handoff` field**: pikuri would learn a host's concept (Puri's
  head, the device a hand-off goes to), and the next datum a host needs
  would be another pikuri change.
- **`summary` moved into `extra`**: `summary` is pikuri's own. Every bundled
  tool writes one, `Agent` derives one for an attachment and a repaired call
  (`INTERRUPTED_SUMMARY`), `Listener::Terminal` prints it, and
  `Tool::Result` holds its rules. `extra` is for what pikuri never reads.
- **The host's own file**: above, *The need*.

## Placement

`D_gem_placement`'s test 3: a seam, not a feature, and only the seam
Puri's hand-off needs now. No reader in pikuri, nothing rendered, one Hash
carried beside `summary` through `Result`, the event, `History` and
`Agent`.

## Open questions

- `Q_attachment_extra`: an attachment `Result` reaches `after_tool_result`
  as an Array, not the `Result` (`tool/result.rb`), so its `extra` is lost on
  that road. Lean: say so in the doc comment, since no tool needs it yet;
  stashing it per call is the pairing trick `D_tool_summary_lines` refused.
- `Q_user_extra`: a way to set it on a user message, `ask(text, extra:)`.
  Lean: not now, no host needs it.
- `Q_extra_validation`: how deep `HistoryFile` checks it. Lean: a Hash with
  String keys; the values are as JSON gave them.

## Graduates into

- Doc comments: `Tool::Result` (the member and its rules),
  `History::Message#extra`, `Event::ToolResult#extra`.
- `design/decisions.md`: a `D_` for why a host-owned Hash beside `summary`,
  rather than a typed field or the host's own file.
- `CHANGELOG.md`: the new member on `Tool::Result`, `Event::ToolResult` and
  `History::Message`.
- pikuri-workshop: `HistoryFile`'s doc comment on the `'extra'` key.
