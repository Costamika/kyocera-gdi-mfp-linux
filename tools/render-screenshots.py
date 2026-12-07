#!/usr/bin/env python3
"""Render terminal-style PNGs for the README from plain text fixtures.

Run with the repo root as cwd (or as the script's parent directory).
"""
from pathlib import Path

from PIL import Image, ImageDraw, ImageFont

ROOT = Path(__file__).resolve().parent.parent
OUT = ROOT / "docs" / "screenshot"
OUT.mkdir(parents=True, exist_ok=True)

FONT_CANDIDATES = [
    "/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf",
    "/usr/share/fonts/truetype/ubuntu/UbuntuMono-R.ttf",
]
FONT_BOLD = [
    "/usr/share/fonts/truetype/dejavu/DejaVuSansMono-Bold.ttf",
]

BG = (24, 24, 27)
FG = (232, 232, 232)
GREEN = (0x7A, 0xE0, 0x7B)
BLUE = (0x5C, 0xB6, 0xFF)
DIM = (0x9A, 0x9A, 0x9E)
PROMPT = (0x50, 0xFA, 0x7C)


def pick(cands):
    for c in cands:
        if Path(c).exists():
            return c
    raise SystemExit("no monospace font found; install fonts-dejavu-core")


FONT_PATH = pick(FONT_CANDIDATES)
FONT_BOLD_PATH = pick(FONT_BOLD)


def render(text, out_name, highlight=()):
    """Render `text` to PNG; substrings in `highlight` are coloured blue."""
    lines = text.splitlines()
    font = ImageFont.truetype(FONT_PATH, 16)
    bold = ImageFont.truetype(FONT_BOLD_PATH, 16)
    probe = ImageDraw.Draw(Image.new("RGB", (1, 1)))

    line_h = 24
    pad_x, pad_top = 24, 20
    pad_right = 40
    max_w = max((probe.textbbox((0, 0), ln, font=font)[2] for ln in lines), default=0)
    img_w = pad_x + pad_right + max_w
    img_h = pad_top * 2 + line_h * len(lines)

    img = Image.new("RGB", (img_w, img_h), BG)
    draw = ImageDraw.Draw(img)

    for i, ln in enumerate(lines):
        y = pad_top + i * line_h
        if i == 0 and ln.startswith("$"):
            draw.text((pad_x, y), "$", font=bold, fill=PROMPT)
            rest = ln[1:]
            draw.text((pad_x + 12, y), rest, font=bold, fill=FG)
            continue
        x = pad_x
        if ln.startswith("  device") or ln.startswith("устройство"):
            draw.text((x, y), ln, font=font, fill=DIM)
            continue
        remainder = ln
        while remainder:
            hit = next((h for h in highlight if h in remainder), None)
            if hit is None:
                draw.text((x, y), remainder, font=font, fill=FG)
                break
            before, _, after = remainder.partition(hit)
            if before:
                draw.text((x, y), before, font=font, fill=FG)
                x += probe.textbbox((0, 0), before, font=font)[2]
            draw.text((x, y), hit, font=font, fill=BLUE)
            x += probe.textbbox((0, 0), hit, font=font)[2]
            remainder = after

    img.save(OUT / out_name, optimize=True)
    print("wrote", OUT / out_name, img.size)


# Real output captured on a working FS-1120MFP, serial redacted.
render(
    "\n".join(
        [
            "$ lpstat -p Kyocera_FS-1120MFP -v",
            "printer Kyocera_FS-1120MFP is idle.  enabled since Thu 03 Dec 2026",
            "device for Kyocera_FS-1120MFP: usb://Kyocera/FS-1120MFP?serial=XXXXXXXXXXXX",
            "",
            "$ lp -d Kyocera_FS-1120MFP ~/Documents/report.pdf",
            "request id is Kyocera_FS-1120MFP-1 (1 file(s))",
            "",
            "$ lpstat -W completed -o Kyocera_FS-1120MFP",
            "Kyocera_FS-1120MFP-1    alice      1024   Thu 03 Dec 2026 09:04:11",
        ]
    ),
    "cli-print.png",
    highlight=("Kyocera_FS-1120MFP", "usb://Kyocera/FS-1120MFP?serial=XXXXXXXXXXXX"),
)

render(
    "\n".join(
        [
            "$ scanimage -L | grep kyocera",
            "device `kyocera:libusb:001:011' is a Kyocera FS-1120 multi-functional device",
            "",
            "$ scanimage -d 'kyocera:libusb:001:011' --mode Color --resolution 300 \\",
            "    --source Platen -o page.png",
            "Scanning infinity pages, incrementing by 1...",
            "Scanning page 1",
            "Scanned page 1. (scanner status = No document loaded)",
            "Scanning page 2, done.",
            "Stopping scanner...",
            "$ file page.png",
            "page.png: PNG image data, 1700 x 2338, 8-bit/color RGB, non-interlaced",
        ]
    ),
    "cli-scan.png",
    highlight=("kyocera:libusb:001:011", "page.png"),
)
