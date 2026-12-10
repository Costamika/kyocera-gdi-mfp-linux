#!/bin/sh
# Detach the kernel usblp driver from Kyocera MFP devices so the SANE
# backend (libusb) can access the scanner interface without conflict.
for f in /sys/bus/usb/drivers/usblp/*:*; do
    [ -e "$f" ] || continue
    dev="$(basename "$f")"
    case "$dev" in
        *:*) echo "$dev" > /sys/bus/usb/drivers/usblp/unbind 2>/dev/null || true ;;
    esac
done
exit 0
