<p align="center">
  <img src="docs/app-icon.png" width="112" height="112" alt="Snowfall app icon">
</p>

<h1 align="center">Snowfall</h1>

<p align="center">Realistic, interactive snowfall for your Mac desktop.</p>
<p align="center"><a href="https://github.com/zhurakov/snowfall/releases/latest/download/Snowfall.dmg"><strong>Download for macOS</strong></a></p>
<p align="center">macOS 14 or later · Apple silicon and Intel</p>

<p align="center">
  <a href="https://github.com/zhurakov/snowfall/releases/download/v1.2.0/Snowfall-demo.mp4"><img src="docs/demo.jpg" width="800" alt="Snowfall demonstration: snow accumulated on a window"></a><br>
  <a href="https://github.com/zhurakov/snowfall/releases/download/v1.2.0/Snowfall-demo.mp4">Watch the 32-second demo</a>
</p>

Snowfall brings a little winter to your desktop without replacing your wallpaper. Built with Swift, AppKit, and Metal, it lives in the menu bar and stays out of your way.

## Features

- Layered, click-through snowfall behind and in front of windows, across connected displays.
- Natural wind, drifting ice crystals, and cursor-generated air currents in all three modes.
- Snow accumulation along exposed window tops; brush the edge or move a window to shed the powder.
- Wallpaper-aware lighting, EDR highlights on supported displays, and adaptive rendering to reduce power use.

## Installation

1. Download [Snowfall.dmg](https://github.com/zhurakov/snowfall/releases/latest/download/Snowfall.dmg) and open it.
2. Drag Snowfall to Applications, or launch it from the disk image and select **Install**.
3. Open Snowfall from Applications. If macOS blocks the first launch because the app is not notarized, verify that you downloaded it from this repository, then use **System Settings → Privacy & Security → Open Anyway**.

A universal ZIP is also available on the [Releases](https://github.com/zhurakov/snowfall/releases) page.

## Usage

Select the snowflake in the menu bar to choose a depth mode:

| Mode | Effect |
| --- | --- |
| 3D Depth (Behind & In Front) | Snow behind windows, with foreground flakes and window snowbanks. |
| Behind Windows | Snow over the wallpaper, behind your apps. |
| Above Windows | Snow in front of your apps, without intercepting clicks. |

Use **Pause**, **Resume**, or **Quit** from the same menu.

## Privacy

Snowfall runs locally with no third-party dependencies, network requests, analytics, Screen Recording, or Accessibility permissions. It reads the current wallpaper for lighting when accessible; if macOS denies access, it uses neutral lighting instead.

## Build from source

Requires macOS 14 or later and the Xcode Command Line Tools.

```sh
git clone https://github.com/zhurakov/snowfall.git
cd snowfall
./build.sh
open build/Snowfall.app
```

The build script creates a universal app, DMG, and ZIP in `build/` and runs the built-in self-tests. To run the tests separately:

```sh
build/Snowfall.app/Contents/MacOS/Snowfall --self-test
```

## License

[MIT](LICENSE).
