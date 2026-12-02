<p align="center"><img src="docs/icon.png" width="128" alt="Tessera's icon: nine mosaic stones, one of them lit"></p>

# Tessera

Tessera keeps windows you tiled together, together. Arrange a few windows edge to edge, for example
with [Rectangle](https://rectangleapp.com). When you later switch to one of them, Tessera brings the
others forward too, and the window you picked stays on top. Move one of them away by hand and it
leaves the group.

Tessera also has an optional window switcher, off until you turn it on in its menu: Cmd-Tab then shows
thumbnails of your windows, and each group of tiled windows is a single entry, pictured as it sits on
your screen.

It is a small menu bar app for macOS. It sends nothing anywhere: it makes no network connections.

## Install

You need a Mac with Apple silicon (M1 or newer) and macOS 14 or later.

1. Download **[Tessera.zip](https://github.com/janfabig/tessera/releases/latest/download/Tessera.zip)**
   from the [latest release](https://github.com/janfabig/tessera/releases/latest) and unzip it. You get a
   folder *Tessera* with Tessera.app and a how-to.
2. Drag **Tessera.app** itself (not the folder) into your Applications folder.
3. Double-click Tessera there. It is not notarised by Apple, so macOS blocks it the first time: click
   **Done** (not Move to Trash), open System Settings → Privacy & Security, scroll down, click
   **Open Anyway** next to Tessera, confirm with your password or Touch ID and choose **Open**.
   Or run this once in Terminal instead:

   ```bash
   xattr -dr com.apple.quarantine /Applications/Tessera.app
   ```

4. Tessera opens no window and has no Dock icon: look for its nine squares in the menu bar. macOS asks
   for **Accessibility** access: click *Open System Settings* and turn on Tessera under
   Privacy & Security → Accessibility. Tessera needs it to see and raise windows and starts working
   right away.

The first time you open it from your Applications folder, Tessera adds itself to your Login Items, so it
starts when you log in.

**Updating:** quit Tessera from its menu, replace Tessera.app with the new one and open it as in step 3.
If it then does nothing, remove the old Tessera entry under Privacy & Security → Accessibility with the
minus button and open Tessera again.

## Use

**Groups.** Tile two or more windows edge to edge: left and right half, a half next to two quarters,
thirds, and so on. They form a group as soon as you place them. Switching to any member with Cmd-Tab,
the Dock, a click or AltTab brings the whole group forward. Groups are per display. Tessera remembers
them while you stay logged in, also when it restarts, as long as your displays have not changed in the
meantime.

**Window switcher.** Grouping works with AltTab or any other switcher. Only Tessera's own switcher
competes for the keys: to use it, quit AltTab (and turn off its start at login), then click Tessera's
icon in the menu bar and tick *Window Switcher*. Thumbnails need the **Screen Recording** permission,
which macOS asks for at that moment; after allowing it, choose *Quit & Reopen* (or quit Tessera and open
it again). Until then the switcher shows app icons.

| Keys | What they do |
| --- | --- |
| Cmd-Tab | Show the windows of the current desktop, the last used first, followed by minimized windows and those of hidden apps. A quick tap switches straight back to your previous window. |
| Option and the key above Tab | Show only the front app's windows (`^` on a German keyboard, `` ` `` on a US one). |
| Tab, Shift-Tab, arrow keys | Move through the list while holding Cmd (or Option). |
| Let go of Cmd (or Option), or click | Switch to the selected window. A group brings all its windows forward. |
| Return, on a group | Show the group's windows one by one. Picking one there brings only that window forward. |
| Q | Quit the selected app, or all apps of a selected group. The switcher stays open: the app's windows fade, and leave the list once it has quit. If it is still running a few seconds later, for example because it asks about unsaved work, they turn back to normal. |
| Esc | Back from a group to all windows, or close the switcher. |

While the switcher is on, macOS's own Cmd-Tab is turned off, so it cannot appear in password fields
either. Tessera turns it back on when you turn the switcher off or quit Tessera.

**Menu.** The icon in the menu bar (nine squares) has:

- *Window Switcher*: on or off.
- *Pause Grouping*: switching raises only the window you pick, and the switcher shows group members
  separately, until you untick it.
- *Start at Login*.
- *Hide Menu Bar Icon*: Tessera keeps working. To bring the icon back, open Tessera.app again while it
  runs (if it was not running, open it twice).
- *Quit Tessera*.

## Uninstall

Quit Tessera from its menu, which gives Cmd-Tab back to macOS, then move Tessera.app to the Trash.
Remove its leftover entries under System Settings → General → Login Items and under
Privacy & Security → Accessibility and Screen Recording.

## Build from source

You need Xcode or the Command Line Tools (Swift 6).

```bash
make test   # run the tests
make run    # build Tessera.app and install it into /Applications/Vibecode, then open it
make zip    # build Tessera.app and pack it with the how-to into dist/Tessera.zip
```

`make run` installs into `/Applications/Vibecode`; change `INSTALL` in the Makefile to install elsewhere.

macOS ties Tessera's permissions to its code signature. Builds you make yourself are signed ad hoc, so
every changed build needs its permissions granted again, unless a keychain holds a code-signing
certificate named **Tessera Code Signing**: the Makefile then signs with it and macOS keeps the
permissions. A self-signed certificate is enough.

The grouping logic lives in `Sources/TesseraCore` and is covered by tests. The app around it, in
`Sources/Tessera`, uses the Accessibility API to watch and raise windows, an event tap for the
switcher's keys, and ScreenCaptureKit for thumbnails.

## Limits

- Groups are recognised from window positions, so windows that merely sit flush next to each other
  can count as a group, and gaps of more than a few points between tiles form none.
- Tessera forgets its groups when you log out, restart the Mac or change your displays.
- When you open a group with Return and pick one window, the group's other windows from the same app
  can still come forward with it, because macOS brings an app's windows forward together.
- If Tessera is force-quit (for example with `kill -9`) while the switcher is on, Cmd-Tab does nothing
  until you open Tessera again or log out. After an ordinary crash Tessera gives it back.

## Privacy

Tessera looks at the position and order of your windows. For the switcher it also reads their titles
and pictures, which stay in memory only. In its preferences it saves window numbers and positions (for
the remembered groups), your display sizes and a marker for the current login session. It never stores
or logs window titles.

## License

Tessera is licensed under the [Apache License 2.0](LICENSE).

Tessera is not affiliated with Rectangle or AltTab.
