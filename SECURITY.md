# Security

## Reporting a vulnerability

Please report security problems privately through GitHub: on this repository's **Security** tab, choose **Report a
vulnerability**. Do not open a public issue for them. Include the Halo version (About page), the macOS version, and
what an attacker needs (same network, local account, physical access).

Only the latest release is supported. Fixes ship as a new release through the in-app updater and Homebrew.

## What Halo can do on your Mac

- **Accessibility.** Halo needs Accessibility permission to install an event tap on scroll events, which is how it
  reverses scrolling per device. The tap sees scroll events only, never key presses. While an agent records
  (`--diagnostics --record`), the last 512 scroll events are kept in memory for the diagnostics export.
  With **Clip Queue** on, Halo also uses it to press ⌘V when you click **Paste Next** or use its shortcut, and to ask
  the app in front which window has focus and which sheets it shows (see below).
- **Bluetooth.** Halo reads battery levels through the standard Battery Service of devices that are already
  connected. It does not pair or connect to anything new.
- **Local network.** Only after you pair with another Mac (see below).
- **System log.** Halo runs `/usr/bin/log`, filtered to Universal Control and Bluetooth (`bluetoothd`) messages, to
  notice Universal Control handoffs and to read speaker batteries and call-mode switches while audio plays. Only the
  facts it parses are kept; see "What is written to disk".
- **Updates.** Sparkle checks `https://halo.liuzhekan.com/appcast.xml` once a day if you agreed when asked (it asks
  on the second launch), otherwise only when you choose **Check for Updates…**. An update is installed only if it is
  signed with Halo's own update key (`SUPublicEDKey` in `Info.plist`); Gatekeeper's Developer ID check is not relied
  on for that, since anyone can notarize a replacement under their own Developer ID.
- **Agents.** `halo --diagnostics` and `halo --set …` reach the running app through a macOS distributed
  notification, so any process running as your user can ask for a diagnostics export or change a device's reverse
  setting, scroll speed or a speaker's microphone rule. That is the same trust as anything else running as you; Halo
  shows a notification for each change (if notifications are allowed) and records it in the event log with
  `by: agent`.

Nothing is sent anywhere except to the Mac you paired with and to the update feed.

## Pairing two Macs

Pairing uses numeric comparison, as Bluetooth does. Both Macs commit to a one-time X25519 public key before seeing
the other's, then show the same six digits derived from both halves; you confirm on both. Each Mac reveals its half
once per attempt, so someone in the middle cannot try many keys to find a matching code: the chance that the digits
match by accident is one in a million per attempt. Pairing is only as good as that comparison: if the digits differ,
choose **Don't Match**. The 32-byte long-term key is derived from the one-time keys, bound to both Macs' IDs, stored
in the login keychain (service `Halo`) and never sent over the network.

## The link between paired Macs

- **Encryption.** TLS 1.2 keyed with the pairing key, using `TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256`: every
  connection also runs an ephemeral key exchange, so traffic recorded today stays unreadable even if the pairing key
  leaks later (forward secrecy). macOS still accepts plain PSK when the other end offers only that, so
  Halo checks the negotiated suite once connected and drops any connection without forward secrecy.
- **What travels.** The computer name, whether Halo is reversing, the menu's devices (name, kind, battery level),
  each device's settings (name, reverse, speed; applied by the other Mac only while **Sync Scrolling Settings** is
  on), link-check results, and, with **Share Clipboard** on, clipboard contents (below). Serial numbers and
  Bluetooth addresses are not sent.
- **The two switches are shared.** **Sync Scrolling Settings** and **Share Clipboard** are ticked when you pair, and
  whichever Mac changed one last wins: turning one on or off on either Mac turns it on or off on both.
- **What the other Mac can do.** Show your devices; with **Sync Scrolling Settings** on, change this Mac's reverse
  and speed settings; with **Share Clipboard** on, read this Mac's current clipboard whenever it asks (below) and
  replace it. Pair only with a Mac you control.
- **Discovery is not authenticated.** Halo advertises a Bonjour service (`_halo._tcp`) whose TXT record carries a
  random Halo ID, the host name and the port. Anyone on the same network can see it, and can advertise a fake one
  with your other Mac's ID. Halo would try to connect there, fail the TLS handshake (no key), and the link would not
  come up: a way to disrupt it, not to read or change anything. Link checks may then probe the wrong address (a ping
  and two TCP connects, no data). Halo does not advertise or browse until you pair.

## Clipboard sharing

On unless you untick it when pairing, and shared between the two Macs (above). When the pointer moves to the other
Mac through Universal Control, Halo sends what you copied during this visit: plain text, RTF, HTML and images, up to
16 MB. The other Mac can also ask for this Mac's current clipboard at any time (its menu has a button for it),
whatever was copied and when, concealed passwords included; Halo answers unless this Mac's screen is locked. Items
that apps mark as transient, auto-generated or relayed from another device (the nspasteboard.org markers) are never
sent, and neither is a copied file (in Finder or another app): the clipboard then holds only the file's address on
this Mac, its name and perhaps its icon, and Halo does not open the file. Items a password manager marks as concealed
**are** sent, because you may mean to paste that password on the other Mac; the other Mac keeps the concealed marker,
shows only "Password · Hidden" in its menu, and clears its clipboard after 90 seconds (or at sleep or lock) if
nothing replaced it. A password copied from an ordinary app carries no marker and is treated as text. Halo discards a
read if the clipboard changes while it is taking the copy's data and privacy markers. Received contents stay in
memory only and are written to the clipboard as current-host-only (so Universal Clipboard does not pass them on). At
sleep, lock, when sharing is turned off or when you unpair, Halo drops everything it holds from the other Mac
(received, waiting or half-arrived contents), and clears a concealed password it wrote if the clipboard still holds
it. Text or an image it already wrote to the clipboard stays there, like anything else you copied, until something
replaces it. Logs record only types and sizes.

## Clip queue

Off until you turn it on in **Clip Queue** settings; it works with or without a paired Mac. While it is on, Halo checks the
clipboard's change count twice a second (macOS has no notification for it). Copies that replace one another between
checks can be missed. Halo keeps up to 10 copies and 64 MB, each for 30 minutes, in memory only. The same
markers as above keep transient, auto-generated and relayed items out, and a concealed password is never kept.
A copy Halo puts back on the clipboard is not taken in again. A clip from the other Mac that Halo writes to the
clipboard is kept like a copy, marked with that Mac's name, and written back as current-host-only, as it was the
first time. At sleep, lock or when the switch goes off, everything is dropped. Collecting resumes from the current
clipboard after waking or unlocking, without picking up contents left while it was locked. A copy from the other
Mac also goes whenever Halo drops what it holds from that Mac (above). An image's uncompressed TIFF is not kept
beside its PNG, JPEG or HEIC. Logs record only types and sizes.

A copy whose text looks like an API key or a private key (beginning `sk-` with digits in it, a GitHub token, an AWS
access key ID, or a PEM or PGP private key) is kept but hidden: the shelf, and the menu on the Mac it arrives at,
show **Key · Hidden** and no part of it, and the log notes only that it was hidden, with its types and sizes. It
pastes, can be clicked and dragged like any copy. It never goes over in a batch (below), but if it is still the
clipboard when you leave this Mac, or the other Mac asks for the clipboard, clipboard sharing sends it as it sends
anything copied. When the clip queue puts it back on the clipboard (Paste Next, a click or a drag from the shelf), it
adds the concealed marker, so clipboard sharing then sends it as a password and other clipboard histories that honour
the marker leave it out. Recognition goes by these patterns only, so a key in another format is shown like any text.

**Let Agents Read and Clear Clip Queue** in Settings → Clip Queue gives agents permission to list copies, read a copy
and clear the entire queue with `Halo --clips`. This switch is off by default and appears only while Clip Queue is
on. Neither `--set` nor the paired Mac can change it. The command asks the running app over a Unix socket,
`clips.sock` in Halo's folder, which exists only while the clip queue is on (and Halo is running) and which only this
user can open; Halo answers only a process that is the same Halo (it checks the code signature of the other end) and
checks the switch on every request. Before sending a list or a copy, Halo checks again. It discards the reply if
access was revoked, the queue was turned off, the Mac locked or any requested copy left the queue while the
reply was being prepared. Each answered request is noted in the event log with the copies' kinds and sizes, never
their contents, and shown without a notification: the shelf, Halo's menu and the switch's row say when an agent last
read or cleared the queue, and the shelf marks each copy whose content an agent saw. These traces go with the copies
(at lock, sleep, a clear, or after 30 minutes). A listing cuts each text at 2,000 characters; reading one copy gives up to 1,000,000. A copy is named by at
least 4 characters of its id, so a row number cannot name another copy by chance. A copy hidden as a key is listed
only as a key, with its types and sizes, and is never read out; text converted from rich or web text is scanned again
and withheld the same way if it then looks like a key. A copied file is given as its path, and Halo does not open it.
An image is written to a file only when that one copy is read, in the same folder and with the same lifetime as an
image dragged from the shelf. Reading changes nothing: not the clipboard, the run the shortcut pastes, what was
carried to the other Mac, or how long a copy stays. Like Clear on the shelf, `Halo --clips --clear` removes every
copy from the queue, including hidden keys. Software already running as you could change Halo's settings or read
the clipboard itself. A copy marked as read by an agent that you did not ask to read it means something else ran
`Halo --clips`; turn the switch off.

With **Share Clipboard** on on both Macs and the clip queue on on the other one (its snapshot says so), leaving this
Mac through Universal Control carries more than the current clipboard: the copies of the latest run that were not
pasted with the shortcut yet, up to 10, each with how long ago it was copied. Only what clipboard sharing carries
goes (text, rich text, web text and an image as PNG; never files or a password), each copy at most 16 MB, one after
another over the same encrypted link. The receiving Mac keeps up to 64 MB of an incoming batch, discarding its
oldest parts first. If a batch goes under Earlier, the current local batch keeps priority for space. A copy that
came from the other Mac is never sent back, and one already carried is not sent again. Turning the clip queue off or
clearing it stops what is left of a batch still on its way. If the clipboard is to follow the batch on its own (a
password, say), it is read when you leave, so something copied after coming back is not sent. The other Mac keeps
them in its clip queue, marked with this Mac's name, and drops them as it drops anything else from here.

The paste shortcut (⌃⌥V unless changed in Settings, or none) is registered as a single system hot key, so Halo is
told of that combination and sees no other key. While a new shortcut is being recorded, Settings reads the keys
typed into its own window only, and checks the new keys against the shortcuts macOS has turned on (the list in
System Settings > Keyboard > Keyboard Shortcuts). Clicking **Paste Next** or pressing its shortcut puts the next
copy on the clipboard and posts one ⌘V to the app that had focus when the paste was requested. If the app or its
focused window changed, or the window cannot be confirmed, Halo cancels the paste before taking the entry out of the
queue. Halo checks the window the accessibility query names against the app's on-screen window numbers and levels
at the moment of the press: that window, which may be a floating panel, must be in front within its own level, with
only its own sheets ahead of it. Windows of the app at other levels, such as a palette or picture-in-picture, do not
stop a paste. If the app answers late while windows of several levels are showing, the paste is cancelled. Before
⌘V the same window must still have focus and still be in front within its level; the focus is asked once more just
before the copy is written to the clipboard, so a cancelled paste leaves the clipboard as it was. A switch made in
the few milliseconds the clipboard takes to write is not caught: a move to another window of the same app then gets
the paste, and a move to another app cancels it with the copy already on the clipboard. The panel preserves
keyboard focus. A shortcut needs two of ⌃ ⌥ ⌘, or ⌃ or ⌘ with ⇧. It can still be one another app uses, in which case
that app stops getting it. The expanded panel can appear in screenshots, recordings and screen sharing. Choose
**Collapse Clip Queue** in the Halo menu to hide its previews before sharing. A copied file is kept as its path.
An image dragged from the shelf also offers a file, for apps that take a dropped image only as a file (web pages, and apps
built on them such as Chrome or Claude). It is written the first time an app the image is dragged over asks for it,
in a folder readable only by this user under the user's temporary folder; the file is deleted when its copy leaves
the queue, and the folder when Halo quits or starts.

## What is written to disk

`~/Library/Application Support/Halo/`: settings and per-device rules, the event log (one file a day, kept 30 days;
no scroll events, clipboard contents, key presses, pairing digits, serial numbers or Bluetooth addresses; devices
appear under the same keyed IDs as in the export), and the latest diagnostics export. An image dragged from the clip
queue's shelf onto an app that asks for a file, or read with `Halo --clips <id>`, is the only clipboard content
written, and only while its copy is in the queue (see above). Device IDs in the export are an HMAC of the device identity with a random key kept on this
Mac, so exports from different Macs cannot be linked by device. The pairing key is in the keychain.

## Known limits

- Halo uses private HID event functions to read which device sent a scroll; they are looked up at launch and Halo
  does not process events if they are missing. A macOS update can change them.
- The clipboard trigger uses an undocumented Universal Control notification.
- The clip queue confirms the paste window with a private accessibility function (`_AXUIElementGetWindow`), looked up
  when first needed. If a macOS update removes it, **Paste Next** and its shortcut cancel the paste in any app that
  reports a focused window, which is nearly every app; clicking a copy on the shelf still puts it on the clipboard.
- The clip queue cannot see ⌘V, so copies pasted the ordinary way stay in it. The paste shortcut starts from the
  latest run of copies (each within two minutes of the one before) and stops at its end; older copies stay on the
  shelf to click.
- The first release supports macOS 26 or later on Apple silicon. Automated tests run on macOS 26. Two-Mac
  Universal Control has been tested on macOS 27.2.
