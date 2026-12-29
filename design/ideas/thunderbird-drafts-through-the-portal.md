# Thunderbird drafts from a Flatpak: open them through the desktop's portal

For Puri as a Flatpak
([its idea](https://github.com/mvysny/puri/blob/master/design/ideas/flatpak.md)). In a sandbox there is
no `thunderbird` command, so {Pikuri::Thunderbird::Launcher} raises "not found on PATH" and no
compose, reply or event draft opens. The OpenURI portal opens all three. Two things have to change:
what the launcher runs, and where the draft file is staged.

## What was tried

On 2026-12-29, on Ubuntu 26.04 in a VM with a headless GNOME session, from a probe Flatpak on the GNOME
runtime 51, with Thunderbird 162 as Ubuntu's snap and as Flathub's. The probe called the portal
itself; pikuri didn't run.

- **All three open as they do today:** a reply's `.eml` as a compose window from the identity its `From`
  names, with its Cc, `References` and quote; an `.ics` in the import wizard; a `mailto:` in a compose
  window.
- **The file can be in the app's own cache.** The portal shares that one file, so the snap's rule
  against hidden folders (`pikuri-thunderbird/design/architecture.md` § "Platform confinement") doesn't
  matter on this road, and Puri can mount the profile read-only.
- **The portal starts Thunderbird** if it isn't running (tried with the snap).
- **The default app gets the draft, not Thunderbird by name.** With a second mail app installed, GNOME
  asks "Open With".
- **Success means handed over, not opened:** the portal also answered 0 when no window came up in the
  Thunderbird being watched.

Not tried: a Thunderbird from the host's packages. The other road, Thunderbird's own D-Bus remote
(`OpenURL` on `org.mozilla.thunderbird.<profile>`), is closed: AppArmor refuses a Flatpak's call to the
snap.

## The launcher

**The lean: run `xdg-open`, no D-Bus client.** The GNOME runtime has one that is not the usual script
but a small program calling the portal: its binary names `OpenFile` and `OpenURI` (seen
2026-12-29, not run). `Launcher.new(thunderbird_bin: 'xdg-open')` would run it already, with the path
or the `mailto:` that `Launcher#launch` gets. The fallback would be: no `thunderbird` on `PATH`, then
`xdg-open`.

If it falls short, `gdbus call` can pass an open file, which `OpenFile` wants, and is in the runtime too.

To try first, from a sandbox:

- Does `xdg-open` open an `.eml`, an `.ics` and a `mailto:` as the probe did?
- **Does the "Open With" dialog outlive it?** A portal may drop a request once its caller leaves the
  bus, and `xdg-open` may exit at once.
- Does it exit non-zero when the portal refuses? `setsid --fork` hides that either way, as it returns
  before the command ends. The detach is there so that pikuri's exit doesn't kill Thunderbird; here the
  portal starts Thunderbird, so running `xdg-open` in the foreground may be right, if it doesn't wait
  for the dialog.

## The outbox

{Pikuri::Thunderbird::Profile#outbox_dir} is in the snap's folder or in the profile, both read-only in
Puri's sandbox. Through the portal it can be a private temp folder ({Pikuri::Paths.new_temp}).
Through the `thunderbird` command it must stay where it is: the snap can't read a hidden folder.

**So the outbox follows from the road, not from the profile,** and whoever picks the road should pick
both. `Handoff` is where they meet: it holds the profile that stages and the launcher that opens.

## What the model is told

`Handoff#opens_thunderbird?` stays true, as a window does open on this machine. But the descriptions and
checklists promise Thunderbird, and here it may be another app, or a dialog first. The offered
wording, for a host that shows a button, is wrong too.

This isn't the "host's `Launcher`" that `D_thunderbird_handoff` rejected: that was for a phone, where
the window opened in another room.

## Open questions

- `Q_who_picks`: pikuri by itself, as soon as `thunderbird` isn't on `PATH`, or the host, by passing a
  `Handoff`? By itself is the lean: every host in a sandbox needs it. But the host's `Handoff` gets no
  profile from {Pikuri::Thunderbird::Extension}, which finds it only in `configure`.
- `Q_outside_a_sandbox`: should the fallback run there too? It would open drafts for whoever has only
  Flathub's Thunderbird, once a `profile_dir` names its profile. But there `xdg-open` is the ordinary
  script, which may hand over a plain path that Flathub's sandbox can't see.
- `Q_wrong_app`: an `.eml` in another mail app may open as a mail to read, not a draft, as `X-Unsent`
  is a convention. Should pikuri check the default app, or leave it to the host's setup? Puri plans
  such a check in its first screen.
- `Q_wording`: one text that is true on both roads ("a window opens for the user to review"), or a third
  set?

## When it graduates

The portal's behaviour goes to `pikuri-thunderbird/design/architecture.md`, § "Hand-off mechanics" and
§ "Platform confinement", the choice of road to the yardoc of `Launcher` and `Profile#outbox_dir`, and
the wording, if it changes, to `D_thunderbird_handoff`. Then Puri bumps pikuri and mounts the profile
`:ro`.
