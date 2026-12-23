# RingLight: PD200X light control for macOS

A small menu bar app that controls the LED ring on the **Maono PD200X** podcast microphone. It talks to the mic directly over USB HID, so you don't need Maono's software, drivers or any third-party libraries.

- Turn the ring on and off
- Set brightness from 0 to 100%
- Pick a color: white, red, orange, yellow, green, cyan, blue, pink, or the animated wave and rainbow effects
- **On Air** button: full-brightness red with one click; click again to return to whatever was showing before
- Optional: turn the ring off while the mic is muted
- Optional: open at login
- A command-line mode for scripts and shortcuts

It needs macOS 13 (Ventura) or later and runs on Apple silicon and Intel Macs.

## Install the prebuilt app

1. Download `RingLight-1.0.zip` from the [latest release](https://github.com/davidgeller/pd200x-lightcontrol/releases/latest).
2. Unzip it and move `RingLight.app` into `~/Applications` (or `/Applications`).
3. Open it. A mic icon appears in the menu bar; RingLight has no Dock icon or window.

The app is ad-hoc signed, not notarized by Apple, so the first time you open it macOS may say it can't verify the developer. To get past that, do either of these:

- Right-click `RingLight.app`, choose **Open**, then click **Open** again. On recent macOS versions you may instead need **System Settings > Privacy & Security**, then **Open Anyway**.
- Or clear the download flag in Terminal:

  ```bash
  xattr -dr com.apple.quarantine ~/Applications/RingLight.app
  ```

If you'd rather not run a downloaded binary, build it yourself instead. It takes a few seconds.

## Build from source

You only need Apple's command-line tools; the full Xcode isn't required.

```bash
xcode-select --install          # skip if you already have Swift
git clone https://github.com/davidgeller/pd200x-lightcontrol.git
cd pd200x-lightcontrol
./build.sh
```

`build.sh` compiles `RingLight.swift`, wraps it in an app bundle, signs it ad-hoc, installs it to `~/Applications/RingLight.app`, checks that it can reach the mic, and opens it. It quits and replaces an earlier copy that's still running, so run it again after you change the code.

The app is a single Swift file, `RingLight.swift`, written with SwiftUI and IOKit.

## Using it

Click the mic icon in the menu bar to see:

- **Ring light**: switches the light on or off.
- **Color swatches**: picking one also turns the light on.
- **Brightness slider**
- **On Air**: red at 100%. **End On Air** puts back the previous color, brightness and on/off state.
- **Turn off while muted**: the ring follows the mic's mute button.
- **Open at login**

The menu bar icon shows the state: an outlined mic when the ring is off, a filled mic when it's on, and a record symbol while On Air.

### Command line

The app binary also works as a command-line tool:

```bash
RL=~/Applications/RingLight.app/Contents/MacOS/RingLight

$RL status     # prints e.g. "on, green, 70%"
$RL on
$RL off
$RL 40         # brightness, 0-100
$RL blue       # white red orange yellow green cyan blue pink wave rainbow
```

It exits with 0 on success, 1 if the mic isn't found or didn't answer, and 2 for an unknown command. On Air is only in the menu, since ending it needs to remember what was showing before.

## Troubleshooting

- **"PD200X not found"**: check the USB-C cable and use a data cable, not a charge-only one. The app looks for USB vendor `0x352F`, product `0x0104`.
- **"macOS blocked access"**: allow RingLight in **System Settings > Privacy & Security > Input Monitoring**, then quit and reopen it.
- **The menu doesn't match the ring**: the app reads the state back from the mic each time you open the menu. If you also changed the light with Maono's software or a button on the mic, open the menu again.

## How it works

The PD200X has a 64-byte vendor HID report (report ID `0x4B`) for reading and writing settings registers. RingLight only ever **writes** these four lighting registers:

| Register | Meaning | Values |
|---|---|---|
| `0x2036` | Light on/off | 0 or 1 |
| `0x2037` | Brightness | 0–100 |
| `0x2038` | Color | 0–9: white, red, orange, yellow, green, cyan, blue, pink, wave, rainbow |
| `0x2039` | Off while muted | 0 or 1 (can't be read back) |

Packets look like `4B C4 <len> 00 00 <type> <16-bit words, little endian> <checksum>`, zero-padded to 64 bytes. The checksum is the two's complement of the byte sum. Writes are type 3, and range reads are type 6. After every change the app reads the registers back, so the menu always shows what the mic actually did.

The mic has other registers, including firmware-update mode and factory reset. RingLight never touches them, and any change to it should keep it that way.

## Credits

The protocol details come from [letopg/pd200x-linux](https://github.com/letopg/pd200x-linux) (see its PROTOCOL.md) and [advnpzn/pd200x](https://github.com/advnpzn/pd200x).

This project isn't affiliated with or endorsed by Maono.

## License

MIT. See [LICENSE](LICENSE).
