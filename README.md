# ADB Bridge

Small macOS menu-bar helper that turns a USB ADB connection into a Wi‑Fi ADB connection.

## Behavior

- Connect the phone by USB once, then choose **Connect wirelessly from USB**. ADB Bridge uses the already-authorized USB session to run `adb tcpip 5555`, finds the phone's Wi‑Fi IP, retries the connection, and remembers the endpoint. No pairing PIN is needed.
- Automatic polling uses the same USB bootstrap while **Auto-connect** is enabled.
- Secure Android Wireless debugging is a separate, newer mode. It can be paired manually from **Pair secure wireless manually…** using `adb pair`; the app then discovers `_adb-tls-connect` services through mDNS.
- USB, legacy TCP, and secure Wireless debugging transports are grouped into one device when Android exposes the same Wi‑Fi MAC or serial.
- Remove the USB cable after the menu shows `Connected`.
- The app retries automatically while **Auto-connect** is enabled.
- The primary menu action is **Connect wirelessly from USB**. **Disconnect wireless** removes network ADB connections while leaving USB available.
- Each device submenu shows its identity and all connected transports, with actions to disconnect or clear its saved endpoint.
- **Launch at Login** uses macOS's native login-item service.
- Choose an external `scrcpy` folder from **Scrcpy → Choose scrcpy folder…**. Open **Devices → [your device] → Scrcpy → Open device window** to launch **Full phone screen**, **Camera**, or **Isolated app** over USB or Wireless. The same scrcpy window can be captured by OBS on macOS using Window Capture. Scrcpy is intentionally not bundled.
- Scrcpy keeps one process per device/mode/transport feed: Screen and Camera can run simultaneously on the same phone, while launching the same feed again replaces only that feed. **Stop scrcpy for this device** stops all feeds for that phone, and multiple devices can run independent windows.
- Camera flash/torch is off by default. Use **Devices → [your device] → Scrcpy → Camera flash** to turn it on; active camera feeds restart with the selected setting.
- **Feed audio** can be set to On or Muted separately for every device/feed/transport. Muting uses scrcpy's `--no-audio` option. Scrcpy does not expose a per-process output-volume control, so volume remains controlled by macOS; adding a true per-feed volume mixer would require a separate audio-routing layer.
- **Feed rotation** is saved separately for each device, feed type, and USB/Wireless transport. Choose **Devices → [your device] → Scrcpy → Feed rotation** and select 0°, 90°, 180°, or 270°; an already-running matching feed restarts automatically with the new orientation.
- **Settings → Choose ADB binary…** overrides the detected system ADB. **Scrcpy → Choose scrcpy folder…** selects another scrcpy folder. Both choices and **Scrcpy command parameters** are saved for future launches.
- **Scrcpy → Set isolated app package…** saves the package used by the Isolated app preset; **Clear isolated app package** resets it. The preset uses scrcpy's `--new-display --start-app` flow. Camera source selection is saved per device: from a device's **Scrcpy → Camera source** submenu, choose the default, front-facing, back-facing, external, or a specific camera ID. **List cameras on this device…** shows the IDs available on that phone. Camera mode uses `--video-source=camera` and requires Android 12 or newer.
- A true windowless OBS feed uses scrcpy's V4L2 sink, which is Linux-only. On macOS, use the scrcpy window with OBS Window Capture; the menu labels this explicitly rather than offering a non-working no-window feed.

The app uses the Android SDK's `adb` from one of these locations:

- `~/Library/Android/sdk/platform-tools/adb`
- `/opt/homebrew/bin/adb`
- `/usr/local/bin/adb`

The app first uses a selected ADB binary, if configured, then searches the normal system locations and the current `PATH`. ADB is intentionally not bundled.

## Build

```bash
./scripts/build-app.sh
open "dist/ADB Bridge.app"
```

The app is ad-hoc signed for local use. A Developer ID signature is needed for a polished public distribution outside the App Store.

## Limitations

The phone must be on the same trusted Wi‑Fi network as the Mac. Android typically resets `adb tcpip` after a reboot, so a USB bootstrap may be needed again after the phone restarts.

## Reset connections completely

ADB Bridge uses the USB-bootstrap method (`adb tcpip 5555`), not Android's pairing-code workflow. To return the phone to USB-only ADB:

```bash
adb devices
adb -s <usb-serial> usb
adb disconnect
adb kill-server
```

To forget secure Wireless debugging pairings as well, open **Developer options → Wireless debugging → Paired devices**, select the Mac, and choose **Forget**. **Revoke USB debugging authorizations** removes all trusted computer keys and will require a new confirmation the next time USB debugging is used.
