#!/bin/zsh
# Build and flash the "Remote" firmware (Bluetooth keyboard + mouse for up to 5 iPhones).
#   ./flash-remote.sh <usb-serial-number>      e.g. ./flash-remote.sh 10:BD:A3:62:61:00
# The serial number is required so the main PhoneNotify board can never be flashed by mistake.
# Needs arduino-cli with esp32:esp32@3.2.0 and NimBLE-Arduino 2.x.
set -e
cd "$(dirname "$0")/remote"
SER="$1"
[[ -z "$SER" ]] && { echo "usage: $0 <usb-serial-number>   (see: ioreg -p IOUSB -l -w0 | grep 'USB Serial Number')"; exit 1; }
# each serial port belongs to the nearest "USB Serial Number" above it in the IORegistry tree
PORT=$(ioreg -r -c IOUSBHostDevice -l -w0 | awk -v want="$SER" -F'"' '
  /"USB Serial Number"/ {sn=$4} /"IOCalloutDevice"/ && sn==want {print $4; exit}')
[[ -z "$PORT" ]] && { echo "board $SER not found"; exit 1; }
FQBN="esp32:esp32:esp32s3:CDCOnBoot=cdc,FlashSize=8M"
# Each iPhone stores ~5 subscription records (CCCDs). NimBLE's default room is 8, and on overflow it
# deletes the OLDEST phone's whole pairing, so pairing a 2nd phone dropped the 1st. 64 = 8 phones.
FLAGS="-DCONFIG_BT_NIMBLE_MAX_CONNECTIONS=5 -DCONFIG_BT_NIMBLE_MAX_BONDS=8 -DCONFIG_BT_NIMBLE_MAX_CCCDS=64"
arduino-cli compile --fqbn "$FQBN" --build-property "compiler.cpp.extra_flags=$FLAGS" \
  --build-property "compiler.c.extra_flags=$FLAGS" --output-dir build .
echo "flashing $SER on $PORT"
arduino-cli upload --fqbn "$FQBN" -p "$PORT" --input-dir build .
