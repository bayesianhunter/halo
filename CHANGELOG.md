# Changelog

## 0.9.1 (2026-12-16)

- Agents can read Clip Queue: `halo --clips` lists it, reads one copy in full (an image as a file) or clears it. Off
  by default; turn on **Let Agents Read and Clear Clip Queue** in Settings → Clip Queue. The shelf and Halo’s menu
  show when an agent last read or cleared the queue, and each copy it saw is marked **Read by Agent**.
- A copy that looks like an API key or a private key is kept but shown only as **Key · Hidden**. Agents can’t read it,
  and it isn’t carried to the other Mac with the queue.
- Clipboard sharing no longer sends a file copied in Finder, which only replaced the other Mac’s clipboard with its name.
- Settings: Clip Queue has its own page, and **Uninstall Halo…** is in About.
- Fixes: empty copies no longer join Clip Queue; page names no longer turn white on light glass; Uninstall no longer
  stalls when Open at Login was never turned on.

## 0.9.0 (2026-11-28)

- Clip Queue (off by default): copy a few things in a row, then click **Paste Next** or press Control + Option + V
  to paste one at a time into the active app, in order. Text, images and files all count. When two or more copies
  follow one another, a tag in the corner shows how many are left until they are pasted. Hover to preview, click to
  keep it open; once the run is pasted it closes by itself. **Open Clip Queue** in the Halo menu opens it at any
  time. Click a copy to put it on the clipboard, or drag it into another app (an image also drops into web pages and
  apps built on them, such as Claude). Copies stay in memory for 30 minutes and are forgotten at sleep or lock. The
  paste shortcut can be changed in Settings under Paste Next, or cleared to use only the shelf. With Share Clipboard
  on and the queue on on both paired Macs, moving to the other Mac with Universal Control carries what is left of the
  current run (up to 10 copies) over, ready to paste out in order there. The other Mac's row in the menu then says
  how many came over and opens the shelf on them.

## 0.8.3 (2026-11-16)

- Clearer battery alerts: low devices waiting to charge take priority, charging stays green, and updates use blue.
- MX Master 2S reports charging and charge completion over Bluetooth. A full mouse still plugged in keeps a green
  point; coarse battery levels stay as reported by the device.
- Bluetooth speakers appear and disappear while the menu is open, including when the system's Bluetooth device
  list is temporarily unavailable.
- Update notes appear as plain text in the update window, with the full version history available separately.

## 0.8.2 (2026-11-13)

- A device plugged in to charge while the menu is open shows its charging plug at once, instead of at the next
  opening.
- A low battery is red only until it is plugged in, as on iOS; while charging, its percentage is the usual grey.
- The paired Mac shows when the other Mac's devices are charging.

## 0.8.0 (2026-11-12)

First public release.

- Scrolling per device: reverse a mouse and keep the trackpad natural (or the other way round), decided by which device
  sent each scroll; devices Universal Control lends from another Mac get their own switch; wheel speed 0.5× to 4×.
- Correct wheel direction in iPhone Mirroring, also over Universal Control; trackpad scrolling remains natural.
- Batteries of mice, keyboards, trackpads, Bluetooth speakers and headphones, with an estimate of how long each lasts.
- Bluetooth speakers kept off the microphone, so music stays at full quality.
- Two paired Macs: each shows the other's devices, scrolling settings can stay in step, and the clipboard can follow
  the pointer through Universal Control; Halo notices when Universal Control leaves input stuck on the other Mac.
- Uninstall Halo… in Settings removes everything Halo put on the Mac: it unpairs (telling the other Mac if it is
  connected), deletes the pairing key, turns off Open at Login, removes its Agent Skill links and moves its files and
  the app to the Trash (an app installed with Homebrew is left to `brew uninstall --cask halo`). `halo --uninstall`
  lists the same without removing anything.
- Feedback: Settings → About → Send Feedback… opens a GitHub issue or an email with the Halo and macOS versions
  written in; clicking the version at the top of the menu copies them.
- For coding agents: `halo --diagnostics`, on-demand checks, a 30-day event log, `--set` for reverse, wheel speed and the speaker microphone rule, and a
  bundled Agent Skill.
