# Native quota chart captures

These captures render the production `QuotaChart` and readout in an offscreen AppKit window at 420 points, exported at 2× resolution. All readings are synthetic. The font bundle was registered before capture.

- `dense-dark.png` shows dotted connections within reported windows. A run with missing reset metadata stays disconnected.
- `sparse-light.png` shows leading missing history and connections between recorded samples.

The captures cover the readout and chart, not the whole popover. They do not verify mouse hover or spoken VoiceOver output. No matching capture of the first-version Agent Tray screen is available.
