<div align="center">

<img src="docs/img/icon.png" width="112" alt="Beltoile app icon">

# Beltoile

**Free, open-source Mac app that casts your screen and sound to a TV, through the TV's own web browser.**<br>
Mirror the Mac or use the TV as a wireless second monitor. No Apple TV, no cable, no dongle, and nothing to install on the TV.

[![Latest release](https://img.shields.io/github/v/release/tahmidxp96/beltoile?style=flat-square&color=1f5fe0&label=release)](https://github.com/tahmidxp96/beltoile/releases/latest)
[![Downloads](https://img.shields.io/github/downloads/tahmidxp96/beltoile/total?style=flat-square&color=1f5fe0&label=downloads)](https://github.com/tahmidxp96/beltoile/releases)
![macOS 14 or later](https://img.shields.io/badge/macOS-14%2B-0c1230?style=flat-square&logo=apple)
![Apple silicon and Intel](https://img.shields.io/badge/Mac-Apple%20silicon%20%2B%20Intel-0c1230?style=flat-square)
![Written in Swift](https://img.shields.io/badge/Swift-native-ff7a59?style=flat-square&logo=swift&logoColor=white)

[**Download for Mac**](https://github.com/tahmidxp96/beltoile/releases/latest/download/Beltoile.dmg) · [Website](https://tahmidxp96.github.io/beltoile/) · [All the ways to cast a Mac to a TV](https://tahmidxp96.github.io/beltoile/cast-mac-to-tv-without-apple-tv.html) · [Report a problem](https://github.com/tahmidxp96/beltoile/issues)

<img src="docs/img/social.png" alt="A TV showing a Mac desktop with Beltoile's remote-control menu on top">

</div>

## Start in a minute

1. Open Beltoile on the Mac and click **Start Casting**.
2. On the TV, open the web browser and go to the address Beltoile shows. The first time, the TV shows a number: click **Allow** on the Mac if it matches. There is nothing to type.
3. Press **OK** on the remote for sound and full screen.

The Mac and the TV must be on the same network.

<div align="center">
<img src="docs/img/start.png" width="32%" alt="Start window with Copy and Second Screen">
<img src="docs/img/waiting.png" width="32%" alt="Window showing the address to open on the TV">
<img src="docs/img/live.png" width="32%" alt="Window while casting, with Auto, Quick and Smooth">
</div>

## What it does

| | |
|---|---|
| **Mirror or extend** | Show a copy of your screen, or use the TV as a wireless second screen and drag windows onto it. |
| **Sound on the TV** | The Mac's sound plays on the TV, and the Mac can mute itself meanwhile. |
| **Auto mode** | Quick while you use the mouse or type, then smooth video with matched sound when you sit back. If the TV's video player stumbles, quick pictures take over until it works again. |
| **Sharp text** | In quick mode only the parts of the screen that changed are sent, text first. |
| **Adjusts to your Wi-Fi** | Picture and sound quality change by themselves as the network does. [More](#quality-that-adjusts-itself) |
| **Only the TVs you allow** | A new TV shows a number, and gets in when you click Allow next to the same number on the Mac. You see who is connected and can cut anyone off. [More](#privacy-and-security) |
| **Works with the remote** | A menu made for arrows and OK. It also handles remotes that move a mouse pointer. |
| **Viewing angle** (experimental) | For panels that look washed out from the side: say where you sit, then choose between pictures 1 and 2 on the TV from the Mac. A switch in the window turns it off and on. |
| **Full Mac menus** | Start, stop and change the picture mode from the top menu, the menu bar icon or the keyboard. |
| **Keeps the TV awake** | No screensaver while the Mac casts. |
| **Finds your Mac again** | If the Mac's address or port changes, an open TV page looks for it on your network. |
| **Developer info** | Live graphs of delay, pictures, network and sound, switched on in the TV menu under Settings. |

## Quality that adjusts itself

Beltoile keeps checking how well the TV keeps up, and moves between these steps by itself. Smooth video uses:

| 1080p | 1080p | 1080p | 720p | 720p | 540p |
|:---:|:---:|:---:|:---:|:---:|:---:|
| 10 Mbps | 6 Mbps | 4 Mbps | 2.5 Mbps | 1.5 Mbps | 0.9 Mbps |

- **Sound goes first.** On a slow network it is packed to about a quarter of its size, and the picture waits for it.
- **Text stays sharp.** A still page keeps its detail and gives up smoothness instead. In quick mode, the picture sharpens as soon as it stops moving.
- **It always aims for the top.** As soon as your network has room, usually within half a minute, it goes straight back to the best picture, without restarting the video.
- **Only a real reason lowers it.** A sound gap or a busy moment on a fast network doesn't cost you the 1080p picture.
- **With more than one TV,** each gets its own resolution and bit rate, for up to four TVs at a time in Smooth. Any more share one.
- **Beltoile finds the real bottleneck.** It lowers the picture only while that helps. If a smaller picture is no faster or smoother, the size goes back up.
- **The TV does the work it is good at.** It moves scrolled text and dragged windows itself, so they stay sharp. A TV with power to spare also sharpens video that is smaller than its screen.

## Privacy and security

- **You decide who watches.** A new TV shows a number, and the Mac shows the same one with **Allow** next to it. If someone else on your network asks, their number is different. When you aren't near the Mac, you can type its 4-digit code on the TV instead, or turn that off. After that the TV connects by itself.
- **See who is connected.** The Mac lists every device. **Disconnect** cuts one off at once, and **Remove** makes it ask again.
- **Each TV has its own key.** The Mac stores only a fingerprint of it, and a copied key is refused while the real TV is watching.
- **Closed to outsiders.** Guessing the code stops after a few tries, and other websites and addresses outside your network are refused.
- **It stays at home.** The picture never goes through the internet, and there is no account. The only outside contact is the check for updates every half hour, which you can turn off.

**What it doesn't protect:** the stream is not encrypted, because TV browsers refuse the kind of certificate a home app can make for itself. Someone who can listen in on your network could see the picture or copy a key, so use a network you trust. The Mac's name is visible to devices on your network while you cast. The options under **Other Ways to Cast** don't use the code or Allow.

## Install

**Download:** get [Beltoile.dmg](https://github.com/tahmidxp96/beltoile/releases/latest/download/Beltoile.dmg), open it, and drag Beltoile to Applications.

The first time, macOS says it can't check the app. Beltoile is not notarized, because that needs a paid Apple developer membership. If you trust it:

1. Try to open Beltoile once, then close the message.
2. Go to **System Settings → Privacy & Security**, scroll down and click **Open Anyway**.

**Or use Terminal**, for the first install and for updates:

```sh
curl -fsSL https://raw.githubusercontent.com/tahmidxp96/beltoile/main/install.sh | sh
```

[The script](install.sh) checks that the download is complete and undamaged. macOS doesn't show its "can't check the app" message for files downloaded this way, so read the script first if you want to know what it does.

**Updates:** Beltoile checks GitHub when it opens and every half hour, and tells you when there is a new version. Click **Update**: it downloads the new version from this page's releases and compares it with the checksum published there. Then it asks before it quits, installs the update and opens again. Choose **Later** and it installs when you quit. Turn the check off with **Beltoile → Check for Updates Automatically**. Versions before 2.17 are replaced by hand once, as in the first install.

Beltoile was called TellyBeam up to version 2.20. Its Update button brings the new name, and keeps your settings, your allowed TVs and the Screen Recording permission.

When you first cast, macOS asks for **Screen Recording** permission. Allow it, then reopen Beltoile.

## How it works

```mermaid
flowchart LR
  A[Mac screen and sound] --> B{Auto mode}
  B -->|You are using the mouse| C[Quick<br>changed squares over WebSocket]
  B -->|You are watching| D[Smooth<br>H.264 and AAC video]
  C --> E[Page in the TV's browser]
  D --> E
  E -->|speed and stalls| B
```

The Mac serves one web page on your own network and the TV opens it. The picture never goes through the internet. The only outside contact is the check for updates on GitHub. [ENGINEERING.md](ENGINEERING.md) has the details.

## Good to know

- **Use it on a network you trust.** The stream is not encrypted. See [Privacy and security](#privacy-and-security).
- **Protected video stays black.** Netflix, Apple TV and similar services block screen capture. Use the TV's own app for those.
- **Not for fast games.** There is always some delay.
- **The second screen uses an undocumented part of macOS,** so a macOS update could break it.
- **Tested on few TVs so far:** a Sony Android TV and an Android TV box. If yours works, or doesn't, please [say so in an issue](https://github.com/tahmidxp96/beltoile/issues).
- **If your TV supports AirPlay, try that first.** It is built into the Mac.
- **It isn't Miracast.** Macs can't send to a TV's "Screen mirroring" input. [Why, and what works instead](https://tahmidxp96.github.io/beltoile/miracast-on-mac.html).

## Guides

- [How to cast a Mac to a TV without Apple TV](https://tahmidxp96.github.io/beltoile/cast-mac-to-tv-without-apple-tv.html): five ways compared
- [How to use a TV as a wireless second monitor for a Mac](https://tahmidxp96.github.io/beltoile/tv-as-second-monitor-mac.html)
- [Miracast on a Mac: why it doesn't work, and what does](https://tahmidxp96.github.io/beltoile/miracast-on-mac.html)

## Build it yourself

You need only Apple's Command Line Tools (`xcode-select --install`).

```sh
git clone https://github.com/tahmidxp96/beltoile.git
cd beltoile
./build.sh
open Beltoile.app
```

`./build.sh --release` builds for Apple silicon and Intel. `tests/run.sh` checks casting against simulated receivers and needs ffmpeg.

## License

[MIT](LICENSE). You can use, change and share the code, as long as you keep the copyright notice.
