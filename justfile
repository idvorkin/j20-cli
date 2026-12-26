installed := "/Applications/J20.app"

# J20.app is its own app so the Input Monitoring grant covers only this viewer, not the terminal.
# A real signing identity keeps that grant across rebuilds; ad-hoc signing (-) loses it each time.
build:
    mkdir -p J20.app/Contents/MacOS
    cp Info.plist J20.app/Contents/
    swiftc -O -parse-as-library j20.swift -o J20.app/Contents/MacOS/j20
    id=$(security find-identity -v -p codesigning | awk '/Apple Development/{print $2; exit}'); codesign --force --sign "${id:--}" J20.app

# Live window; every event is also written to logs/
ui: build
    open J20.app

# Window with fake events, no ring or permission needed
demo: build
    ./J20.app/Contents/MacOS/j20 --demo

# Link /Applications to this checkout's build. Linked, not copied: the app writes logs/ beside its real location.
install: build
    rm -rf "{{installed}}"
    ln -s "{{justfile_directory()}}/J20.app" "{{installed}}"
