# J20 ring viewer

A small Mac app that shows what each button and swipe on the J20 Bluetooth ring sends: held buttons, movement, raw
reports, and a list of gestures you can label. It can also block the ring, so you can press things without driving
the Mac.

It listens to the J20 only (Bluetooth `248A:8251`) and never sends it any settings. Every event is saved in `logs/`
on your Mac.

```bash
just demo      # fake events; no ring or permission needed
just ui        # the live window
just install   # link it into /Applications
```

It needs macOS, Swift (Xcode or the Command Line Tools) and [just](https://github.com/casey/just). macOS asks for
Input Monitoring and Bluetooth the first time.
