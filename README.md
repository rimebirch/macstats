## MacStats

<img src="assets/Screenshot_MacStats.png" alt="MacStats" width="600">

### Lighter. Faster. Simpler.

MacStats is a native macOS menu bar system monitor designed for simplicity, speed, and minimal resource usage.

Keep an eye on your CPU, memory, disk, and network activity through a compact Liquid Glass panel that blends seamlessly into macOS.
- Lightweight — On-demand monitoring that stops sampling when the panel is closed.
- Fast — Direct access to native macOS system APIs.
- Simple — One click to open, one click to close.
- Native — Built entirely with Swift and AppKit.
- Minimal — One Swift file. Zero third-party dependencies. No unnecessary features.
Everything you need at a glance. Nothing in your way.

### Build from Source

#### Requirements
- macOS 26.0 or later
- Xcode Command Line Tools (with Swift 6 support)

#### Build & Run
```bash

git clone https://github.com/rimebirch/macstats.git
cd macstats
bash build.sh
open build/MacStats.app

```
