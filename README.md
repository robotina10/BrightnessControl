<div align="center">
  <img src="docs/brightness-control.png" alt="BrightnessControl for macOS, with a sunrise and brightness slider logo" width="1000">
  <h1>BrightnessControl</h1>
  <p>Adjust your Mac and external displays from the menu bar.</p>
  <p><strong><a href="https://github.com/robotina10/BrightnessControl/releases/latest/download/BrightnessControl.dmg">Download for macOS</a></strong> · <a href="https://janmacura.com/brightnesscontrol">Website</a> · <a href="https://github.com/robotina10/BrightnessControl/releases/latest">Release notes</a></p>
  <p>macOS 13 Ventura or later · Apple Silicon and Intel · Free and open source</p>
</div>

## Install

1. Download **BrightnessControl.dmg** using the link above and open it.
2. Drag **BrightnessControl** into **Applications**. If you're updating, quit the running app first and replace the old copy.
3. Open **BrightnessControl** from Applications, then click the BrightnessControl icon in the menu bar.

The app is ad-hoc signed. If macOS blocks the first launch, go to **System Settings → Privacy & Security**, choose **Open Anyway**, and confirm. [Apple's first-launch instructions](https://support.apple.com/en-us/102445)

## What it does

| Feature | How it works |
| --- | --- |
| Per-display brightness | Adjust each display or sync them with one slider. Hardware control and software dimming are labeled in the menu. |
| External monitors | DDC/CI controls the backlight on supported monitors and connections on Apple Silicon. Software dimming is available where hardware control is unavailable. |
| XDR boost | Compatible built-in MacBook Pro displays can use their available HDR headroom. The boost pauses while the screen is locked. |
| Brightness keys | F1/F2 adjust the display you're working on and show an on-screen indicator. Use **Change…** next to the brightness keys to set your own shortcuts. Holding the increase key stops at the standard brightness limit before entering XDR boost. |
| Menu bar visibility | Turn off **Show in menu bar** to hide the icon while keeping brightness keys active. Reopen BrightnessControl from Applications or Spotlight to open the controls. |
| Persistent settings | Brightness values are remembered per display. Launch at login can be toggled in the menu. |

## Privacy and permissions

The app works offline. It has no accounts, analytics, or telemetry. Display identifiers and brightness settings stay in local macOS preferences so the app can match monitors across reconnects.

Accessibility is optional. Enable **Intercept system brightness keys** if you want to use Apple's native brightness keys, or grant Accessibility from the menu for more precise focused-window targeting. The app uses that access for brightness-key events and window position and size. The sliders work immediately with the default settings.

## Build from source

Open the included `BrightnessControl.xcodeproj` and run the **BrightnessControl** scheme, or build it with Xcode's command-line tools.

```sh
xcodebuild -project BrightnessControl.xcodeproj -scheme BrightnessControl -configuration Release -derivedDataPath build build
```

The build produces `build/Build/Products/Release/BrightnessControl.app`. If you change `project.yml`, regenerate the project with [XcodeGen](https://github.com/yonaskolb/XcodeGen).

The app probes private macOS APIs for hardware brightness and DDC/CI. Gamma-based software dimming handles supported displays when hardware controls are unavailable. XDR boost uses a Metal overlay.

## Credits and license

Display control draws on [MonitorControl](https://github.com/MonitorControl/MonitorControl), [m1ddc](https://github.com/waydabber/m1ddc), and [Alin Panaitiu's DDC research](https://alinpanaitiu.com/blog/journey-to-ddc-on-m1-macs/). The XDR overlay draws on [BrightIntosh](https://github.com/niklasr22/BrightIntosh) and [BrightXDR](https://github.com/starkdmi/BrightXDR).

[MIT License](LICENSE)
