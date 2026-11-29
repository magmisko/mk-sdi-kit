#!/usr/bin/python3
"""Generates Sources/DeckLinkKit/Capabilities/DeckLinkTables.generated.swift from the pinned DeckLink SDK header.

Usage, always with the system Python in isolated mode (standard library only):
    /usr/bin/python3 -I scripts/gen-decklink-tables.py [--check] [--root DIR]

Without --check the file is written. With --check nothing is written: the output is regenerated into a temporary
file and compared with the committed file; any difference prints a unified diff and exits 1. --root names the
repository (default: the folder above scripts/). An app's negative controls can run this script on temporary copies.

The source is vendor/decklink-sdk/DeckLinkAPIModes.h, which must be the file pinned in vendor/SDK-pin.json. Every
constant of the BMDDisplayMode and BMDPixelFormat enums is parsed, and a line that does not parse fails the run.
A FourCC comment must spell the value (big-endian ASCII) or the run fails. Constants without a FourCC comment keep an
empty FourCC. The output has no timestamps and uses LF line endings, so the same header always gives the same bytes.
"""

import argparse
import difflib
import hashlib
import json
import os
import re
import shutil
import sys
import tempfile

HEADER_NAME = "DeckLinkAPIModes.h"
PIN_PATH = os.path.join("vendor", "SDK-pin.json")
HEADER_PATH = os.path.join("vendor", "decklink-sdk", HEADER_NAME)
OUTPUT_PATH = os.path.join("Sources", "DeckLinkKit", "Capabilities", "DeckLinkTables.generated.swift")
DEFAULT_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# One enum constant on one line: name = /* 'FourCC' */ value, with the FourCC comment, the trailing comma and a
# trailing // comment all optional (the last constant of an enum has no comma).
CONSTANT = re.compile(
    r"(?P<name>bmd[A-Za-z0-9_]+)\s*=\s*(?:/\*\s*'(?P<fourcc>[^'*/]*)'\s*\*/\s*)?"
    r"(?P<value>0x[0-9A-Fa-f]+|[0-9]+)\s*,?\s*(?://.*)?$"
)
FOURCC_TEXT = re.compile(r"[A-Za-z0-9 ]{4}")


def fail(message):
    sys.stderr.write("gen-decklink-tables: FAILED - %s\n" % message)
    sys.exit(1)


def read_pin(root):
    path = os.path.join(root, PIN_PATH)
    try:
        with open(path, "r", encoding="utf-8") as handle:
            pin = json.load(handle)
    except (OSError, ValueError) as error:
        fail("%s cannot be read: %s" % (PIN_PATH, error))
    if not isinstance(pin, dict) or not isinstance(pin.get("version"), str) or not isinstance(pin.get("files"), dict):
        fail("%s needs a string version and a files object" % PIN_PATH)
    return pin


def read_header(root, pin):
    path = os.path.join(root, HEADER_PATH)
    try:
        with open(path, "rb") as handle:
            data = handle.read()
    except OSError as error:
        fail("%s cannot be read (run scripts/setup-decklink-sdk.sh first): %s" % (HEADER_PATH, error))
    actual = hashlib.sha256(data).hexdigest()
    pinned = pin["files"].get(HEADER_NAME)
    if actual != pinned:
        fail("%s is not the pinned SDK %s header (sha256 %s, pinned %s)"
             % (HEADER_PATH, pin["version"], actual, pinned))
    try:
        return data.decode("utf-8")
    except UnicodeDecodeError as error:
        fail("%s is not UTF-8: %s" % (HEADER_PATH, error))


def enum_body(text, enum_name):
    bodies = re.findall(r"enum " + enum_name + r" \{(.*?)\n\};", text, re.S)
    if len(bodies) != 1:
        fail("%s: expected one enum %s, found %d" % (HEADER_NAME, enum_name, len(bodies)))
    return bodies[0]


def parse_value(text):
    if text.startswith("0x"):
        return int(text[2:], 16)
    return int(text, 10)


def parse_constants(body, prefix, enum_name):
    constants = []
    for raw in body.split("\n"):
        line = raw.strip()
        if not line or line.startswith("/*") or line.startswith("//"):
            continue
        match = CONSTANT.match(line)
        if not line.startswith(prefix) or match is None:
            fail("%s: cannot parse this line of enum %s: %s" % (HEADER_NAME, enum_name, line))
        name = match.group("name")
        fourcc = match.group("fourcc") or ""
        value = parse_value(match.group("value"))
        if not 0 <= value <= 0xFFFFFFFF:
            fail("%s: %s is outside UInt32" % (HEADER_NAME, name))
        if fourcc:
            if FOURCC_TEXT.fullmatch(fourcc) is None:
                fail("%s: %s has the FourCC comment '%s', which is not four letters, digits or spaces"
                     % (HEADER_NAME, name, fourcc))
            spelled = int.from_bytes(fourcc.encode("ascii"), "big")
            if spelled != value:
                fail("%s: FourCC '%s' of %s is not the value 0x%08X (its ASCII bytes are 0x%08X)"
                     % (HEADER_NAME, fourcc, name, value, spelled))
        constants.append((name, fourcc, value))
    if not constants:
        fail("%s: no constants found in enum %s" % (HEADER_NAME, enum_name))
    return constants


def code_line(name, fourcc, value):
    return "        DeckLinkCode(name: \"%s\", fourCC: \"%s\", value: 0x%08X)," % (name, fourcc, value)


def swift_source(version, displays, formats):
    lines = [
        "// Generated by scripts/gen-decklink-tables.py from DeckLink SDK %s — do not edit." % version,
        "",
        "/// One constant of a DeckLink SDK enum: its `bmd...` name, its FourCC (\"\" when the SDK gives none) and its value.",
        "public struct DeckLinkCode: Hashable, Sendable {",
        "    public let name: String",
        "    public let fourCC: String",
        "    public let value: UInt32",
        "",
        "    public init(name: String, fourCC: String, value: UInt32) {",
        "        self.name = name",
        "        self.fourCC = fourCC",
        "        self.value = value",
        "    }",
        "}",
        "",
        "/// The DeckLink SDK %s enums BMDDisplayMode and BMDPixelFormat, in header order." % version,
        "public enum DeckLinkTables {",
        "    public static let sdkVersion = \"%s\"" % version,
        "",
        "    public static let displayModes: [DeckLinkCode] = [",
    ]
    lines += [code_line(name, fourcc, value) for (name, fourcc, value) in displays]
    lines += [
        "    ]",
        "",
        "    public static let pixelFormats: [DeckLinkCode] = [",
    ]
    lines += [code_line(name, fourcc, value) for (name, fourcc, value) in formats]
    lines += [
        "    ]",
        "",
        "    /// The display mode with this FourCC. Matching is exact and case-sensitive: \"hp50\" is 720p50, \"Hp50\" is 1080p50.",
        "    public static func displayMode(fourCC: String) -> DeckLinkCode? {",
        "        guard !fourCC.isEmpty else { return nil }",
        "        return displayModes.first { $0.fourCC == fourCC }",
        "    }",
        "",
        "    public static func displayMode(value: UInt32) -> DeckLinkCode? {",
        "        displayModes.first { $0.value == value }",
        "    }",
        "",
        "    public static func displayMode(name: String) -> DeckLinkCode? {",
        "        displayModes.first { $0.name == name }",
        "    }",
        "",
        "    /// The pixel format with this FourCC (exact and case-sensitive, like the display modes).",
        "    public static func pixelFormat(fourCC: String) -> DeckLinkCode? {",
        "        guard !fourCC.isEmpty else { return nil }",
        "        return pixelFormats.first { $0.fourCC == fourCC }",
        "    }",
        "}",
    ]
    return "\n".join(lines) + "\n"


def generate(root):
    pin = read_pin(root)
    text = read_header(root, pin)
    displays = parse_constants(enum_body(text, "_BMDDisplayMode"), "bmdMode", "BMDDisplayMode")
    formats = parse_constants(enum_body(text, "_BMDPixelFormat"), "bmdFormat", "BMDPixelFormat")
    data = swift_source(pin["version"], displays, formats).encode("utf-8")
    return pin["version"], data, len(displays), len(formats)


def check_committed(root, data):
    path = os.path.join(root, OUTPUT_PATH)
    try:
        with open(path, "rb") as handle:
            committed = handle.read()
    except OSError as error:
        sys.stdout.write("gen-decklink-tables: STALE - %s cannot be read (%s); run scripts/gen-decklink-tables.py\n"
                         % (OUTPUT_PATH, error))
        return 1
    # Regenerate into a temporary file, then compare the two files byte for byte.
    scratch = tempfile.mkdtemp(prefix="gen-decklink-tables-")
    try:
        regenerated_path = os.path.join(scratch, "DeckLinkTables.generated.swift")
        with open(regenerated_path, "wb") as handle:
            handle.write(data)
        with open(regenerated_path, "rb") as handle:
            regenerated = handle.read()
    finally:
        shutil.rmtree(scratch, ignore_errors=True)
    if regenerated == committed:
        return 0
    diff = difflib.unified_diff(
        committed.decode("utf-8", "replace").splitlines(True),
        regenerated.decode("utf-8").splitlines(True),
        fromfile=OUTPUT_PATH + " (committed)",
        tofile=OUTPUT_PATH + " (regenerated from " + HEADER_PATH + ")",
    )
    sys.stdout.writelines(diff)
    sys.stdout.write("gen-decklink-tables: STALE - %s differs from the SDK header; run scripts/gen-decklink-tables.py "
                     "and commit the result\n" % OUTPUT_PATH)
    return 1


def parse_args():
    parser = argparse.ArgumentParser(description="Generate the DeckLink FourCC tables from the pinned SDK header.")
    parser.add_argument("--check", action="store_true",
                        help="compare with the committed file; exit 1 with a diff if it is stale; write nothing")
    parser.add_argument("--root", default=DEFAULT_ROOT, help="repository root (default: the folder above scripts/)")
    return parser.parse_args()


def main():
    args = parse_args()
    root = os.path.abspath(args.root)
    version, data, display_count, format_count = generate(root)
    summary = "%d display modes, %d pixel formats, SDK %s" % (display_count, format_count, version)
    if args.check:
        status = check_committed(root, data)
        if status == 0:
            print("gen-decklink-tables: OK (%s)" % summary)
        return status
    path = os.path.join(root, OUTPUT_PATH)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as handle:
        handle.write(data)
    print("gen-decklink-tables: wrote %s (%s)" % (OUTPUT_PATH, summary))
    return 0


if __name__ == "__main__":
    sys.exit(main())
