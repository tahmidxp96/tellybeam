# How Beltoile works inside

Notes for people who read or change the code. The app was called CastMirror up to version 2.8 and TellyBeam up to 2.20.

Mirrors a Mac's screen and sound to a DLNA TV or, experimentally, to a
Miracast receiver that accepts connections over the normal network.

Build with `./build.sh` (Xcode Command Line Tools only), then open `Beltoile.app`.
On first use macOS asks for **Local Network**. Each time you cast, macOS's own picker asks what to share, unless
the app has Screen Recording permission. A build signed ad hoc loses that permission each time it is rebuilt.

## Status
Web page mode was used on a Sony Android TV and an Android TV box. DLNA and Miracast are checked only against the simulated receivers in `tests/`.
**Be careful with DLNA on Sony TVs**: one restarted repeatedly after being told to play. Web page mode is the safe choice.

## What to expect
- **DLNA**: 1080p30 with sound. TVs buffer DLNA video, so expect a delay of several seconds. Good for
  video, slides and photos; not for using the TV as a live monitor or for games.
- **Miracast over network**: low delay by design, but only for receivers listening on TCP 7250. Microsoft
  lists only its 4K adapter as working over Wi-Fi. Older adapters, and Sony's own "Screen mirroring",
  need Wi-Fi Direct, which macOS does not offer to apps. PINs and encryption are not supported.
- The stream is not encrypted. Its address is random, but someone able to watch your network's traffic
  could view it, so use a network you trust.
- Copy-protected video (Netflix, Apple TV and similar) shows as black.

## Command line
    Beltoile.app/Contents/MacOS/Beltoile --discover
    Beltoile.app/Contents/MacOS/Beltoile --dlna 192.168.0.10 [--test-pattern] [--no-audio] [--seconds 30]
    Beltoile.app/Contents/MacOS/Beltoile --miracast 192.168.0.11 [--test-pattern]

`tests/run.sh` checks both paths against fake receivers (needs ffmpeg and python3).

## Web page mode
Click **Start**, then open the address shown in the TV's browser. It works in any browser on
the same network. Press OK for sound and full screen, then an arrow for the menu (arrows, OK, Back), or 0 for a quick mode (least delay, about 15 pictures a second, with sound) for slow browsers.
The page is not encrypted; the 4-digit code changes each time and wrong guesses are limited. Turn off
**Require a code to watch** for a shorter address without a code; anyone on the network can then watch.
From the command line: `--browser [--no-code] [--test-pattern]`.

## Second screen (experimental)
Choose **Second screen** to add a 1920x1080 screen called "Beltoile TV" to the right of your Mac's
and cast that instead of mirroring. This needs Screen Recording permission, which must be granted again after each rebuild
(`tccutil reset ScreenCapture local.tellybeam` clears the old entry). The screen disappears when casting
stops. It relies on an undocumented macOS feature, so a system update could break it.

## Quality, sound and the TV page

- **Adaptive quality** (`Sources/Quality.swift`): each viewer reports its download speed, stalls and dropped pictures every 10 s.
  The stream moves between 1080p at 10 Mbps and 540p at 0.9 Mbps. On a slow link a mostly still screen keeps 1080p and drops to
  15 pictures a second, while moving video drops to 720p. Since 2.19 every viewer has its own stream, see below.
- **Tips**: the TV page shows one suggestion when something holds quality back, such as weak Wi-Fi.
- **Offline page**: an open page keeps its menu, says what to check and reconnects by itself. Without a code, old browsers that
  support AppCache may also open it while the Mac is off.
- **Mac sound**: "Mute this Mac while the TV is playing" mutes the current output and restores it afterwards (`Sources/MacSound.swift`).
- **Sound timing**: in the TV menu, in steps of 0.05 s, remembered on that TV.
- Test flags: `--port N` (keeps an open TV page out of the test), `--busy`, `--still`.
- **Quick mode**: lighter pictures (up to 30 a second) while the screen moves, then one sharp 1080p picture when it stops. It is the
  default for the second screen. Smooth video stays the default for a copied screen. A choice in the TV menu is remembered.

## Version 2
- Quick mode compares each new picture with the last one in 64 x 64 squares (`Sources/Tiles.swift`) and pushes only what changed over
  one WebSocket. At most a few messages are on their way at once, so nothing old waits in the network. Large changes go out light and
  are sharpened afterwards. Browsers without WebSocket get whole pictures (`?whole` forces this).
- If a TV refuses Web Audio, sound goes through its video player instead (`?aac` forces this).
- Test flags: `--pointer` (mouse-like movement), `--break-encoder` (recovery), `--snapshot FOLDER` (pictures of the window).
- `tests/page.py` runs on every build. `tests/check_tiles.swift` is compiled together with `Sources/Tiles.swift`.

## TV menu (2.1)
Button names never change; the state (On, Off, Quick, Smooth) is written below, and the help line says what OK does.
Glass-style menu with a Customize screen: color, text size, position, background, clock, animations, sound timing and Developer info.
Choices are kept on the TV. Developer info shows mode, delay, updates, speed, sound, and the work done by the TV and the Mac;
the same TV-work figures go to `~/Library/Logs/Beltoile.log` every 10 s in quick mode.

Sizes follow the visible page (2.1.3): 1rem is 1/19.2 of the width or 1/10.8 of the height, whichever is smaller, so the menu takes the
same share of the screen on 640 to 3840 wide pages at any scaling. `fit()` shrinks whatever still does not fit. The log notes `page W x H`.

## Auto mode (2.2)
The default on every TV. `Sources/MouseWatch.swift` looks 30 times a second at the mouse on the cast screen. Moving, scrolling, clicking or
typing there switches to quick at once; after 3 s without use, and only while something is playing, the TV gets smooth video with its sound
matched. Coming back too soon doubles the wait (up to 10 s). The quick connection stays open but paused, so going quick needs no new
connection. Each mode stays on screen until the other has a picture. In quick mode one late picture (over 0.12 s) is enough to send lighter ones.
Tests: `tests/check_mouse.swift`, and `--mouse-demo` (5 s of use, 11 s of rest).

## Remote controls (2.2)
The TV page judges each press: arrow keys, arrow buttons that nudge a pointer along one axis (Sony), or a free pointer (diagonal movement, touch).
It switches as soon as the TV's own mode changes, remembers the last kind, and ignores the double when a TV sends both a key and a pointer
move for one press. **Customize > Remote control** overrides it. The log notes `remote: keys`, `push` or `free`.

## Notifications (2.3)
Banners in the TV page (`banner()`): one at a time, away from the menu, never over it. Mode changes (at most one every 8 s), connected, interrupted,
connected again, slow connection with advice, picture running late, video waiting, picture size, app updated. **Customize > Notifications**: All, Important
(problems and advice only) or Off. The prompt for the first OK always shows.

## One sound through both modes (2.4)
In Auto the sound is never handed over. One player keeps it for quick and smooth, and the smooth video stays muted. Only the delay changes: before smooth
video is shown, sound and quick pictures fall back at up to 15% slower speed and the same pitch (`Reel`, or the player's own speed on TVs without Web Audio)
until they are level with it (`onTop`, `swap`). Going quick, the picture is live at once and the sound catches up the same way. Everything is counted in
film time: `X-Film` on `/pcm` and `/aac`, `X-Base` on `/seg`. The TV reports `joined after …s, apart … ms`.
Everyday notifications are a small pill; only problems and advice get a full banner. "Smooth video" always shows.
Pictures carry their film time too, and on the way to smooth video each one waits for its own sound.

## Viewing angle (2.14, experimental)
All choices are made on the Mac, because steering a match with a TV remote did not work well. Matching five gray boxes (2.8) is gone. `AngleMatch` shows picture 1 and 2 on the TV and drops a third of the range with each choice; the last pair is always the original against the result, so a TV that needs nothing keeps its picture. `ViewingAngle.level` is the power (2^level) that red, green and blue are raised to.
Left, right, low and high set the tilt: the edge farther from the seat is seen at a steeper angle and gets more of the correction. The two pictures include that tilt for the spot where they stand.
The TV page only draws the pictures; Back on the remote ends the comparison, and it ends by itself after 5 minutes. It cannot bring back contrast the panel loses, and it changes the picture for everyone watching.
`tests/check_angle.swift` simulates panels and a person choosing.

## Saved page (2.8)
TVs keep the page for a year and ask for the current version when the Mac answers. When it does not, the page asks nearby addresses for `/who` (name and id only, answered only to pages on a home network). The Mac used before is opened by itself at its new address; others are listed.
Installing needs a browser that offers it. Most refuse on plain http addresses and only make a shortcut.

## Pointer and sharp text in quick mode (2.6)
- `Sources/Pointer.swift`: the TV draws the mouse pointer itself, from its place (up to 125 times a second) and its shape. It is left out of the captured picture only
  while every connected TV can do this (`sharePointer`); otherwise it stays in the picture. Over a still screen this cut the pictures a TV has to unpack from 53 to 7 a second.
- When much changes at once, squares with text (`Tiles.edges`) that are not part of something moving go out in full sharpness, in the same message as the light rest.
  Compare with `--test-pattern --words` and `--no-text-first`.
- The encoder's low-latency rate control was measured and left out: 6.4 instead of 6.5 ms for a typical picture, and it ignores the short keyframe distance TVs need.
- A TV that fell back to a gentler way of playing video tries the faster one again after a day, and one refused piece during a switch no longer counts.
- Tests: `tests/check_pointer.swift`, `--mouse-demo`, `--cursor-both`.

## Viewing angle fixes (2.7)
The captured picture is lent to the graphics chip for reading only, and copied first if macOS refuses even that; the log says "Viewing angle on this Mac works" or why it failed.
Light, Medium and Strong are further apart, and the TV shows a short notice after every change. If WebGL does not start on a TV, its report now includes the reason.

## Updates (2.12)
`Sources/Updater.swift` follows GitHub's link to the newest release when the app opens and every half hour (`updateCheck`) and compares the version in it. A newer one is offered once in a message (`updateAsked`), never while casting,
and then stays in the window and menus. Since 2.17 it installs them too, see below. Checks: `tests/update.sh`.

## Sound on slow connections (2.12)
Measured with `node tests/slow_net.js APP quick|auto good|slow|verylow|stalls`, which puts a pretend slow line between the app and Chrome. What was wrong in 2.11, and what changed:
- After a pause the TV had no old sound left, but had to go back 1.5 to 3 s to match the video: it repeated the same 50 ms until level. Now it waits in silence, at most one jump in 3 s.
- Sound took 1.5 Mbps whatever the line. `LightSound.swift` (IMA ADPCM, 0.4 Mbps) is used at the start and at any sign of trouble; full sound returns when the line has room (`Health.roomy`) and has been calm.
- The Mac dropped sound older than 0.8 s; it now resends up to 2.5 s, light and in pieces of half a second.
- The reserve (`lead`) grows from 0.15 to 0.8 s when needed and shrinks again. Running dry fades out and in.
- While a piece of sound is held up, pictures wait (`soundIsLate`). Sound that ran out, and video pieces that take nearly as long to arrive as they play, now lower the quality at once.

## Who may watch (2.12)
Every path except the page shell, its icon and `/who` needs a key: 256 random bits in an HttpOnly, SameSite cookie. The Mac stores only its SHA-256 (`Trust.swift`). A key is made at `/pair` and starts to work when
the person at the Mac clicks Allow, or when the code from the Mac is typed on that page. One of the two is enough (2.13; 2.12 asked for both). Allowed devices need neither. Cutting or removing a device closes its open connections. One key works from one address at a time.
Also: only local addresses may connect, few connections without a key and only for 15 s, 5 wrong codes per address and 20 in all (a 0.2% chance per cast to guess it; Allow still works after that), no foreign host names or sites, hardened runtime, log readable by its owner only.
Not covered: HTTP is not encrypted, so someone who can listen in on the network can see the picture and copy a key. TVs reject home-made certificates, and scripts get no Web Crypto on plain HTTP. Checks: `node tests/security.js APP`.
The code was switched on once for everybody at the first start of 2.12.

## Getting out of the TV page (2.13)
- Pages left open by 2.11 or older got "403" from 2.12 and stayed on their "Casting was restarted" screen; pressing the Mac's name did nothing, as it was at the same address. `/hi` now answers 404 to strangers, which makes old pages load again, and `macOpen` always acts while the page is off.
- Exit (menu, and the screen shown when no Mac casts) stops everything and leaves a plain page that catches no keys. Back leaves full screen and opens the menu on Exit; a second Back closes the menu.
- Steps on the way in use `location.replace`, so the browser's own Back never lands on the approval page, which would send it in again.
- Outside full screen the pointer shows whenever it moves. Checks: `node tests/old_page.js OLDAPP NEWAPP`.

## TV menu and first press (2.14)
- Browsers allow sound and full screen only after a press. `press()` therefore shows a large notice with a moving hand until OK is pressed; after 30 s it shrinks into the corner. It holds still with Animations off or when the TV asks for less motion.
- The menu has five buttons. Settings is a short first page with three pages behind it (`opts[].p`), Back goes up one step, and up or down closes the main menu for every kind of remote.
- The version is in the TV menu and under Settings, Help; on the Mac it is at the bottom of the window and in the menu bar icon's menu.
- `build.sh` stamps the website's style link with a checksum, so a browser never uses an old saved style with a new page.

## Auto survives a stubborn decoder (2.15)
- An Android TV box refused to start its video decoder for a few seconds at a time, mostly after a new picture size. Every refusal used up one of the four ways of feeding the player, and once they were gone smooth video could never start again and Auto switched itself off.
- Now a failed start is retried after 1, 2, 4 and 8 s before the next way is tried. In Auto, running out of ways means a rest of 30 s (doubling up to 5 min) and then the first way again. Auto never ends by itself.
- When the video stops in Auto, the page sends `resume` and the quick pictures take over; the video restarts behind them. New picture sizes and catching up use the same path.
- `tests/bad_decoder.js` plays both cases.

## Finding a Mac on any port (2.15)
- Ports are listed once, in `webPorts`: the Mac takes the first free one, and the TV asks for `/who` on all of them, on its own network and on the usual home networks. An address that stays silent is asked once.
- The same Mac on two ports is two open copies of the app, so the TV lists both. Opening a second copy on the Mac now offers to close the first.
- `tests/find_mac.js` plays a Mac that moved to another port.

## Keeping the TV awake (2.15)
- Chrome keeps the screen on only while a `<video>` plays on a visible page (`video_wake_lock.cc`; muted is fine). Quick mode draws on a canvas, so TVs went into their screensaver. The Screen Wake Lock API needs https and is missing on old TVs.
- `awake()` plays a muted video made from a 16 x 16 canvas (`captureStream`) behind the picture while the Mac casts, and pauses it when the Mac is gone, so the TV can rest then. It uses no video decoder.
- `tests/awake.js` checks that Chrome really asks macOS to keep the display on in quick mode, and stops asking when the cast ends.

## Developer info (2.15)
- The panel has four one-minute graphs (delay, pictures, network, sound in reserve) on one canvas, drawn once a second and only while it is on. It is switched in Settings on the TV.

## No black screen between the modes (2.15)
- A new picture size needs a new decoder, so the page has to start the video again. In 2.14 that emptied the player and the loading logo showed through. It came right after a switch to smooth, as only then the viewers' levels were counted, and again whenever two viewers disagreed.
- Viewers in auto mode now count all the time, and the size is settled before the video starts. When a restart is needed anyway, the quick pictures are on top first; smooth video alone keeps its last picture (`freeze`).
- `tests/no_black.js` watches every frame of the page while the size changes, with a second viewer that has a better connection.
- Test browsers may not reach ports 8080 to 9090, where the person's own cast is, and they are closed when a test crashes.

## Always the best size (2.16)
- What was wrong, found in a real log of a TV that got 540p on a line that never measured below 17 Mbps: every gap in the sound lowered the video a step, whatever the line; slow quick pictures did the same; the way back was one step a minute, was reset by each switch to quick, and after a failed try the wait doubled up to 16 minutes and never shrank. Players that can't be timed never got the top step, a small screen was raised past 720p, and old Chrome reported no dropped pictures.
- `Health` now keeps smooth video and quick pictures apart. Video climbs straight to the best step whose bitrate fits twice into the slower of the last two measurements, after two clean reports. When smooth video starts again it takes that step at once.
- A step is left out only for a measured reason, each step by itself: 30 s after network trouble, 120 s after dropped pictures, doubling (up to 16 min) only when it fails within a minute of being tried. A line that got twice as fast ends the wait. A step that held for 5 min is forgiven.
- Sound gaps and catching up lower the video only on a tight line. On a fast one it takes four in a minute, and the size stays 1080p.
- **Size changes in the middle of the stream**: the page sends the size it has (`z`), gets the remaining old pieces, then new headers in the same `SourceBuffer`. No restart. If the player fails within 15 s of that, the page goes back to restarting (`seam`). Pages without `z` get 409 as before.
- `tests/check_quality.swift` runs the rules on a pretend clock and can replay a log; `tests/slow_net.js APP smooth better|worse` plays through a line that changes.

## News of a new version (2.16)
- The window shows it also while casting, the Dock icon gets a badge, the menu bar icon a dot, and each TV says it once (`newVersion`). What was found is kept between launches.
- `tests/new_version.js` checks the TV's part.

## Window pages (2.16)
The main page stays short; `Model.Pane` holds the page in view (`angle`, `devices`, `another`, `others`). Requests from a TV and problems show on every page. `keepInSight()` moves the window up when it would reach under the Dock.

## One-click updates (2.17)
**Update** looks at the newest release again, downloads `Beltoile.zip` and `Beltoile.zip.sha256` from it, and compares them. The app inside must be whole, be `local.tellybeam`, and hold the version the release names.
It is copied beside the running app and swapped in with one `renamex_np(RENAME_SWAP)`, so there is a complete app at every moment. Then Beltoile quits and a small shell waits for that and opens it again. While casting, the update waits for the cast to end, or is installed at quit.

**What is trusted is the GitHub account.** The checksum lies beside the download, so it catches damage, not a stranger who can publish releases. A different signer is accepted, after a warning that macOS will ask for Screen Recording again. That way no certificate has to be kept.
Where the app can't replace itself (opened from the disk image, or no right to change the folder) it offers the download page.

`build.sh --release` makes the zip for updates and `install.sh`, and `Beltoile.dmg` for people. The update needs the zip and its checksum in every release, under these names. Checks: `tests/update.sh`, which also presses the button through `tests/check_updater.swift`.

## Matching number (2.18)
A new device shows a random number from 10 to 99, and the Mac shows the same number beside Allow (`Ask.number`). No two waiting requests share one. It tells the person which device is asking; it opens nothing and is no secret.
The typed code sits behind **Use a code instead**, for when nobody is at the Mac. **Also accept a typed code** turns it off. Its limits are the same as before. Checks: `node tests/security.js APP`.

## A quality for each TV (2.19)
Each viewer of smooth video has its own `Film`: a video encoder in `Pipeline`, a buffer and a step of the ladder, all chosen by that viewer's own `Health`. There are at most four (`mostFilms`); more TVs join the film nearest to them in quality, and there the slowest decides. A film rests 5 s after its last request and ends after a minute.
Picture sizes are numbered across all films, and a player that comes from another film is told to start afresh (409). Quick pictures also follow each TV's own step. Capture, sound and the viewing angle are still done once for all. Checks: `node tests/two_tvs.js APP smooth|quick`.

## Asking before an update (2.19)
Before it closes, Beltoile asks "Quit Beltoile and update?", unless the person just agreed to that in the message about the new version. **Later** keeps the download: it asks once more after the cast, and installs it at quit.
The new version closes the copy it replaced by itself (`OldSelf`: the same place on disk, or the process named by `--replaces`). Before, it asked the person which copy to keep, because the old one was still closing or still listed by macOS.

## Balance (2.20)
Measured on the author's TV box: quick pictures took about 170 ms at 960 as well as at 640 wide, with 9 ms of unpacking and 0.2 ms of drawing on the box. In smooth video it lost 41% of the pictures at 1080p, 720p and 540p alike. Lowering the picture had cost sharpness and won nothing.
- **Lowering has to help.** `Health` remembers why it went down and compares afterwards: the second smooth report, or the next 15 large quick pictures. No gain means back up, and that reason counts for nothing for 30 or 10 minutes, unless it gets clearly worse.
- **Where the time goes.** A viewer answers each picture with the time it took there, and answers a tiny question four times a second. Developer info shows it as Balance: Mac, waiting, sending, TV.
- **Moving instead of sending.** `Tiles.shift` picks spots by their content in both pictures and lets them vote on one step; `Tiles.moved` then compares every square exactly. Up to 6 rectangles go out as copies ahead of the pictures, ordered so that none covers what a later one reads. Only screens shown dot for dot match exactly; a scaled Retina screen mostly does not, and is sent as before. Films are looked at less and less often.
- **Sharpening on the TV.** `soften` uses the drawing code of the viewing angle, for video smaller than the screen, on TVs that draw it in 8 ms and lose under 5% of their pictures. It is limited to the brightness of the spots around, so there are no halos. Against the original: +1.2 dB for a page at 720p, +1.0 dB at 540p, no change for a photo. A TV that then loses pictures goes without for a day.
- **A hot Mac** (`thermalState` serious) keeps smooth video at 720p until it has cooled.
- **Tried and left out:** extra messages to keep the Wi-Fi awake. One series of pings looked four times faster; alternating rounds showed no difference (29 and 30 ms).
Checks: `node tests/all.js` runs what the changed files can affect, a few at a time, and prints only failures; `node tests/all.js all` runs everything before a release.

## The name Beltoile, and pictures in order (2.21)

- **Name.** The identifier stays `local.tellybeam` and the certificate stays the same: the settings and the Screen Recording permission hang on them. `/who` still says `tellybeam` and `castmirror`, so that open pages of older versions find the Mac.
- **Updates from TellyBeam.** Versions 2.17 to 2.20 want `TellyBeam.zip` with `TellyBeam.app` in it, so every release carries the same app a second time under that name. It lands as `TellyBeam.app`. At its first normal start it renames itself to `Beltoile.app` and opens again, but never over another app.
- **GitHub.** The repository has to be renamed before the release, so that the old address leads to the new one. Never make a new repository called `tellybeam`: that ends the forwarding, and with it the updates of old versions.
- **Pictures in order.** The Mac's encoder never sends pictures out of order, but its header (SPS) doesn't say so. A decoder may then hold back as many as fit, four at 1080p. `SPS.inOrder` adds `max_num_reorder_frames = 0` for every way of casting. A header it can't read goes out unchanged. To compare on a TV: `defaults write local.tellybeam plainHeader -bool YES`, then cast again.
- Whether real TVs get faster by it is not measured yet.
