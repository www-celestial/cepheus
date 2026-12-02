#!/usr/bin/env python3
"""Writes search/unicode_tables.ml, the Unicode data of the text analyzer (search/analyze.ml), from the Unicode Character
Database 16.0.0.

Usage: python3 -I tools/unicode/gen.py UCD_DIR OUT.ml [--expect DIR]

UCD_DIR holds the files of https://www.unicode.org/Public/16.0.0/ucd/ as they are laid out there:
  UnicodeData.txt, CaseFolding.txt, DerivedNormalizationProps.txt, DerivedCoreProperties.txt,
  auxiliary/WordBreakProperty.txt, emoji/emoji-data.txt.
Every file must say version 16.0.0, and so must Python's unicodedata (unicodedata.unidata_version): the script checks
the tables it builds against Python's own normalization and case folding, for every code point, and stops on the
first difference.

With --expect DIR it also writes, for the analyzer's test (test/analyze_test.ml --full), DIR/fold_cp.txt (every code
point whose toNFKC_Casefold is not itself, with Python's result) and DIR/fold_str.txt (random strings of tricky code
points and Python's toNFKC_Casefold of each), so that the OCaml code is checked against Python too.

The tables are one string of bytes, written as base64 text: a per-code-point table is three levels of blocks
(identical blocks stored once, the block sizes those that make the table smallest), read by three lookups:
  prop: bits 0-4 the Word_Break value (UAX #29), bit 5 Extended_Pictographic, bit 6 a letter or a digit (general
        category L* or N*); prop_ascii repeats it for U+0000-007F, one byte each, read directly;
  norm: bit 0 Changes_When_NFKC_Casefolded, bits 1-2 NFC_Quick_Check (0 Yes, 1 Maybe, 2 No), bit 3 a canonical
        decomposition (Hangul syllables excepted), bit 4 changed by diacritic stripping, bit 5 a combining class
        other than 0, bit 6 U+0345 in its NFKD (a text that holds it is folded by way of NFKC, see below),
        bit 7 a compatibility decomposition (its NFKD is not its NFD);
  ccc:  the Canonical_Combining_Class;
  fold, decomp, kdecomp: 16-bit values (see mapping below). fold maps a code point to its NFKC_Casefold (the
        mapping of DerivedNormalizationProps.txt, nothing for a removed code point); decomp to its full canonical
        decomposition; kdecomp to its full compatibility decomposition (NFKD), where it is not the canonical one;
  compose: the primary composites (canonical decompositions of two code points, minus Full_Composition_Exclusion),
        as sorted 6-byte keys (first << 21 | second) and the composite of each in 3 bytes.
"""

import base64
import random
import sys
import unicodedata

VERSION = "16.0.0"
NCP = 0x110000

# Word_Break values, as analyze.ml numbers them
WB = ["Other", "CR", "LF", "Newline", "Extend", "ZWJ", "Regional_Indicator", "Format", "Katakana", "Hebrew_Letter",
      "ALetter", "Single_Quote", "Double_Quote", "MidNumLet", "MidLetter", "MidNum", "Numeric", "ExtendNumLet",
      "WSegSpace"]

# the bits of the norm table, as analyze.ml reads them
NORM_BITS = [("fold", 1, "Changes_When_NFKC_Casefolded"),
             ("qc", 6, "NFC_Quick_Check: 2 Maybe, 4 No, 0 Yes"),
             ("maybe", 2, "NFC_Quick_Check Maybe"),
             ("decomp", 8, "a canonical decomposition, Hangul syllables excepted"),
             ("strip", 16, "changed by diacritic stripping"),
             ("ccc", 32, "a combining class other than 0"),
             ("nfkc", 64, "U+0345 in its NFKD: a text that holds it is folded by way of its NFKC"),
             ("compat", 128, "a compatibility decomposition, other than the canonical one")]

# the blocks of combining marks that diacritic stripping removes
STRIP_BLOCKS = [(0x0300, 0x036F), (0x1AB0, 0x1AFF), (0x1DC0, 0x1DFF), (0x20D0, 0x20FF), (0xFE20, 0xFE2F)]
# letters with no decomposition that stripping maps (lower case: the analyzer strips folded text)
STRIP_LETTERS = {0x00F8: "o", 0x0142: "l", 0x0111: "d", 0x0127: "h", 0x0167: "t", 0x0131: "i", 0x00F0: "d",
                 0x00FE: "th", 0x00E6: "ae", 0x0153: "oe"}

SBASE, LBASE, VBASE, TBASE = 0xAC00, 0x1100, 0x1161, 0x11A7
LCOUNT, VCOUNT, TCOUNT = 19, 21, 28
SCOUNT = LCOUNT * VCOUNT * TCOUNT


def canonical_order(cps, ccc):
    """each run of non-starters sorted by combining class, stably"""
    out = list(cps)
    for i in range(1, len(out)):
        c = out[i]
        cc = ccc[c]
        if cc == 0:
            continue
        j = i
        while j > 0 and ccc[out[j - 1]] > cc:
            out[j] = out[j - 1]
            j -= 1
        out[j] = c
    return out


def die(msg):
    sys.stderr.write("gen.py: " + msg + "\n")
    sys.exit(1)


def read_lines(path):
    with open(path, encoding="utf-8") as f:
        return f.read().split("\n")


def check_version(path, lines):
    head = "\n".join(lines[:5])
    if VERSION not in head:
        die("%s does not say version %s in its header" % (path, VERSION))


def ranges_of(field):
    field = field.strip()
    if ".." in field:
        a, b = field.split("..")
        return int(a, 16), int(b, 16)
    a = int(field, 16)
    return a, a


def property_file(path, check=True):
    """(first, last, fields after the first) of every data line of a UCD property file"""
    lines = read_lines(path)
    if check:
        check_version(path, lines)
    out = []
    for line in lines:
        line = line.split("#", 1)[0]
        if not line.strip():
            continue
        fields = [x.strip() for x in line.split(";")]
        a, b = ranges_of(fields[0])
        out.append((a, b, fields[1:]))
    return out


def hexes(s):
    return [int(x, 16) for x in s.split()] if s.strip() else []


def is_surrogate(cp):
    return 0xD800 <= cp <= 0xDFFF


def main():
    args = sys.argv[1:]
    expect = None
    if "--expect" in args:
        k = args.index("--expect")
        expect = args[k + 1]
        del args[k:k + 2]
    if len(args) != 2:
        die("usage: gen.py UCD_DIR OUT.ml [--expect DIR]")
    ucd, out = args
    if unicodedata.unidata_version != VERSION:
        die("Python's unicodedata is %s, the tables are %s: use a Python whose unicodedata is %s"
            % (unicodedata.unidata_version, VERSION, VERSION))

    # ---- UnicodeData.txt: general category, combining class, decomposition ----
    path = ucd + "/UnicodeData.txt"
    lines = read_lines(path)
    gc = ["Cn"] * NCP
    ccc = [0] * NCP
    decomp = {}  # cp -> (tag or None, [cps]) as the file gives it (one level)
    first = None
    for line in lines:
        if not line:
            continue
        f = line.split(";")
        cp = int(f[0], 16)
        if f[1].endswith(", First>"):
            first = cp
            continue
        if f[1].endswith(", Last>"):
            for c in range(first, cp + 1):
                gc[c] = f[2]
                ccc[c] = int(f[3])
            first = None
            continue
        gc[cp] = f[2]
        ccc[cp] = int(f[3])
        if f[5]:
            parts = f[5].split()
            if parts[0].startswith("<"):
                decomp[cp] = (parts[0], [int(x, 16) for x in parts[1:]])
            else:
                decomp[cp] = (None, [int(x, 16) for x in parts])
    # UnicodeData.txt has no version line: the version is checked through the other files and Python's data
    for cp in range(NCP):
        if is_surrogate(cp):
            continue
        ch = chr(cp)
        if unicodedata.category(ch) != gc[cp]:
            die("general category of U+%04X: file %s, Python %s" % (cp, gc[cp], unicodedata.category(ch)))
        if unicodedata.combining(ch) != ccc[cp]:
            die("combining class of U+%04X differs from Python's" % cp)
        d = unicodedata.decomposition(ch)
        mine = decomp.get(cp)
        mine_s = "" if mine is None else " ".join(([mine[0]] if mine[0] else []) + ["%04X" % x for x in mine[1]])
        if d != mine_s and not SBASE <= cp < SBASE + SCOUNT:  # Python decomposes Hangul syllables by the algorithm
            die("decomposition of U+%04X: file %r, Python %r" % (cp, mine_s, d))

    # ---- DerivedNormalizationProps.txt ----
    path = ucd + "/DerivedNormalizationProps.txt"
    fce = set()
    nfc_qc = [0] * NCP
    nfkc_cf = {}
    cwkcf = set()
    for a, b, f in property_file(path):
        prop = f[0]
        for cp in range(a, b + 1):
            if prop == "Full_Composition_Exclusion":
                fce.add(cp)
            elif prop == "NFC_QC":
                nfc_qc[cp] = {"M": 1, "N": 2}[f[1]]
            elif prop == "NFKC_CF":
                nfkc_cf[cp] = hexes(f[1])
            elif prop == "Changes_When_NFKC_Casefolded":
                cwkcf.add(cp)
    for cp in range(NCP):
        changes = cp in nfkc_cf and nfkc_cf[cp] != [cp]
        if changes != (cp in cwkcf):
            die("U+%04X: Changes_When_NFKC_Casefolded disagrees with its NFKC_CF mapping" % cp)

    # ---- DerivedCoreProperties.txt: Default_Ignorable_Code_Point, for the check of NFKC_CF ----
    di = set()
    for a, b, f in property_file(ucd + "/DerivedCoreProperties.txt"):
        if f[0] == "Default_Ignorable_Code_Point":
            di.update(range(a, b + 1))

    # ---- CaseFolding.txt: full case folding (C and F), checked against Python's str.casefold ----
    full_fold = {}
    for a, b, f in property_file(ucd + "/CaseFolding.txt"):
        if f[0] in ("C", "F"):
            full_fold[a] = hexes(f[1])
    for cp in range(NCP):
        if is_surrogate(cp):
            continue
        want = "".join(chr(x) for x in full_fold.get(cp, [cp]))
        if chr(cp).casefold() != want:
            die("full case folding of U+%04X differs from Python's str.casefold" % cp)

    # ---- word break and Extended_Pictographic ----
    wb = [0] * NCP
    for a, b, f in property_file(ucd + "/auxiliary/WordBreakProperty.txt"):
        if f[0] not in WB:
            die("unknown Word_Break value %s" % f[0])
        for cp in range(a, b + 1):
            wb[cp] = WB.index(f[0])
    extpict = [False] * NCP
    for a, b, f in property_file(ucd + "/emoji/emoji-data.txt", check=False):
        if f[0] == "Extended_Pictographic":
            for cp in range(a, b + 1):
                extpict[cp] = True
    if "Emoji Version 16.0 " not in "\n".join(read_lines(ucd + "/emoji/emoji-data.txt")[:10]):
        die("emoji/emoji-data.txt does not say Emoji Version 16.0")

    # ---- full canonical decompositions, checked against Python's NFD ----
    def canon(cp):
        d = decomp.get(cp)
        if d is None or d[0] is not None:
            return [cp]
        out = []
        for x in d[1]:
            out.extend(canon(x))
        return out

    full_decomp = {}
    for cp in range(NCP):
        if is_surrogate(cp) or SBASE <= cp < SBASE + SCOUNT:
            continue
        c = canon(cp)
        if c != [cp]:
            full_decomp[cp] = c
        if unicodedata.normalize("NFD", chr(cp)) != "".join(chr(x) for x in c):
            die("full canonical decomposition of U+%04X differs from Python's NFD" % cp)

    # ---- full compatibility decompositions (where they differ from the canonical one), against Python's NFKD ----
    def compat(cp):
        d = decomp.get(cp)
        if d is None:
            return [cp]
        out = []
        for x in d[1]:
            out.extend(compat(x))
        return out

    compat_decomp = {}
    for cp in range(NCP):
        if is_surrogate(cp) or SBASE <= cp < SBASE + SCOUNT:
            continue
        k = compat(cp)
        # canonical ordering of the expansion, as NFKD does
        k = canonical_order(k, ccc)
        if unicodedata.normalize("NFKD", chr(cp)) != "".join(chr(x) for x in k):
            die("full compatibility decomposition of U+%04X differs from Python's NFKD" % cp)
        if k != full_decomp.get(cp, [cp]):
            compat_decomp[cp] = k

    # ---- primary composites ----
    pairs = {}
    for cp, (tag, ds) in decomp.items():
        if tag is None and len(ds) == 2 and cp not in fce:
            pairs[(ds[0], ds[1])] = cp
            if unicodedata.normalize("NFC", chr(ds[0]) + chr(ds[1])) != chr(cp):
                die("composition of U+%04X U+%04X differs from Python's NFC" % ds)
        if tag is None and len(ds) == 1 and cp not in fce:
            die("U+%04X: a singleton decomposition outside Full_Composition_Exclusion" % cp)

    # ---- NFKC_CF against Python, for every code point ----
    def py_fold(s):
        # toNFKC_Casefold as Unicode derives it (DerivedNormalizationProps.txt, UAX #44): NFKC, full case folding,
        # Default_Ignorable_Code_Point removed, repeated until nothing changes; then NFC
        while True:
            t = unicodedata.normalize("NFKC", s).casefold()
            t = "".join(ch for ch in t if ord(ch) not in di)
            if t == s:
                break
            s = t
        return unicodedata.normalize("NFC", s)

    fold_cp = []
    for cp in range(NCP):
        if is_surrogate(cp):
            continue
        mapped = "".join(chr(x) for x in nfkc_cf.get(cp, [cp]))
        want = py_fold(chr(cp))
        if unicodedata.normalize("NFC", mapped) != want:
            die("toNFKC_Casefold of U+%04X: table %r, Python %r" % (cp, mapped, want))
        if want != chr(cp):
            fold_cp.append((cp, want))

    # ---- the tables ----
    def strip_changes(cp):
        if cp in STRIP_LETTERS:
            return True
        return any(lo <= x <= hi for x in full_decomp.get(cp, [cp]) for (lo, hi) in STRIP_BLOCKS)

    prop = [0] * NCP
    norm = [0] * NCP
    for cp in range(NCP):
        p = wb[cp]
        if extpict[cp]:
            p |= 1 << 5
        if gc[cp][0] in "LN":
            p |= 1 << 6
        prop[cp] = p
        n = 0
        if cp in cwkcf:
            n |= 1
        n |= nfc_qc[cp] << 1
        if cp in full_decomp:
            n |= 1 << 3
        if strip_changes(cp):
            n |= 1 << 4
        norm[cp] = n

    fold_entries = {cp: m for cp, m in nfkc_cf.items() if cp in cwkcf}
    for cp in range(NCP):
        if ccc[cp] != 0:
            norm[cp] |= 1 << 5

    # toNFKC_Casefold, as UAX #44 words it (each code point mapped, then NFC), is not closed under canonical
    # equivalence when a combining mark folds to code points of another combining class: U+0345 COMBINING GREEK
    # YPOGEGRAMMENI (class 240) folds to the letter U+03B9, so canonical reordering moves the mark before or after
    # the fold. The analyzer folds as NFKC of the case folding of NFKC does (py_fold below, Python's normalize and
    # casefold): a text that holds a code point flagged here (bit 6: U+0345 in its NFKD) is put in NFKC first (the
    # kdecomp table), then folded code point by code point and put in NFC. Every other text folds as the literal
    # definition says, which gives the same there.
    moving = set()
    for cp in range(NCP):
        if ccc[cp] != 0 and any(ccc[x] != ccc[cp] for x in nfkc_cf.get(cp, [cp])):
            moving.add(cp)
    if moving != {0x345}:
        die("the combining marks that fold to another class are %s, not U+0345 alone: analyze.ml relies on it"
            % sorted(moving))
    flagged = 0
    for cp in range(NCP):
        if is_surrogate(cp):
            continue
        if 0x345 in compat_decomp.get(cp, full_decomp.get(cp, [cp])):
            norm[cp] |= 1 << 6
            flagged += 1
        if cp in compat_decomp:
            norm[cp] |= 1 << 7
    sys.stderr.write("gen.py: %d code points hold U+0345 in their NFKD; %d have a compatibility decomposition\n"
                     % (flagged, len(compat_decomp)))
    # and for one code point, folding it and folding its NFD agree
    for cp in range(NCP):
        if is_surrogate(cp):
            continue
        a = unicodedata.normalize("NFC", "".join(chr(x) for x in nfkc_cf.get(cp, [cp])))
        b = unicodedata.normalize("NFC", "".join(chr(y) for x in canon(cp) for y in nfkc_cf.get(x, [x])))
        if a != b:
            die("U+%04X: its fold and the fold of its NFD differ" % cp)
    for cp in range(0x300):
        if nfc_qc[cp] != 0 or ccc[cp] != 0:
            die("U+%04X below U+0300 is not NFC_QC Yes with combining class 0: analyze.ml relies on it" % cp)
    blob = Blob()
    blob.const("fold_max", max(len(m) for m in fold_entries.values()), "the most code points one code point folds to")
    blob.const("decomp_max", max(len(m) for m in full_decomp.values()),
               "the most code points of one canonical decomposition")
    blob.const("kdecomp_max", max(len(m) for m in compat_decomp.values()),
               "the most code points of one compatibility decomposition")
    three_level(blob, "prop", prop, 1)
    blob.part("prop_ascii", bytes(prop[:128]), "prop of the ASCII code points, one byte each, read directly")
    three_level(blob, "norm", norm, 1)
    three_level(blob, "ccc", ccc, 1)
    mapping(blob, "fold", fold_entries)
    mapping(blob, "decomp", full_decomp)
    keys = sorted(pairs)
    kb = bytearray()
    vb = bytearray()
    for (a, b) in keys:
        kb += ((a << 21) | b).to_bytes(6, "big")
        vb += pairs[(a, b)].to_bytes(3, "big")
    mapping(blob, "kdecomp", compat_decomp)
    blob.part("compose_keys", kb, "the primary composites: sorted 6-byte keys, first lsl 21 lor second")
    blob.part("compose_values", vb, "the composite of each key, 3 bytes")
    blob.const("compose_count", len(keys))

    with open(out, "w", encoding="utf-8") as f:
        f.write(HEADER)
        f.write("let unicode_version = \"%s\"\n\n" % VERSION)
        f.write("(* the Word_Break values, as the prop table numbers them (bits 0-4) *)\n")
        for k, x in enumerate(WB):
            f.write("let wb_%s = %d\n" % (x.lower(), k))
        f.write("\n(* the other bits of prop *)\nlet prop_extpict = %d\nlet prop_letter = %d\n" % (1 << 5, 1 << 6))
        f.write("\n(* the bits of norm *)\n")
        for name, bit, what in NORM_BITS:
            f.write("let norm_%s = %d (* %s *)\n" % (name, bit, what))
        f.write("\n")
        f.write(blob.ocaml())
    sys.stderr.write("gen.py: %s written, %d bytes of tables; %d code points fold to something else, %d have a "
                     "canonical decomposition, %d primary composites\n"
                     % (out, len(blob.data), len(fold_cp), len(full_decomp), len(keys)))

    if expect:
        with open(expect + "/fold_cp.txt", "w", encoding="utf-8") as f:
            f.write("# toNFKC_Casefold by Python %s (unicodedata %s), every code point it changes\n"
                    % (sys.version.split()[0], unicodedata.unidata_version))
            for cp, want in fold_cp:
                f.write("%04X;%s\n" % (cp, " ".join("%04X" % ord(ch) for ch in want)))
        rng = random.Random(29)
        pool = sorted(set(
            list(range(0x41, 0x5B)) + list(range(0x61, 0x7B)) + list(range(0xC0, 0x180)) +
            list(range(0x300, 0x370)) + list(range(0x370, 0x400)) + list(range(0x400, 0x460)) +
            [0x1E9E, 0x0130, 0x0131, 0x01C4, 0x01C5, 0x01C6, 0x00DF, 0x00AD, 0x200B, 0x200C, 0x200D, 0x2060, 0xFEFF,
             0x0345, 0x0399, 0x03B9, 0x1FBE, 0x1E9B, 0x212B, 0x2126, 0xFB01, 0xFB03, 0x2460, 0x2474, 0x3392, 0xFDFA,
             0x0958, 0x0915, 0x093C, 0x0B47, 0x0B3E, 0x0B57, 0x0CC6, 0x0CD5, 0x0DD9, 0x0DCF, 0x0F73, 0x0F71, 0x0F72,
             0x3099, 0x309A, 0x304B, 0x30AB, 0xFF76, 0xFF9E, 0x1100, 0x1161, 0x11A8, 0xAC00, 0xAC01, 0xD7A3,
             0x1D15E, 0x1D165, 0x1D16E, 0x2F800, 0xF900, 0x05B0, 0x05BC, 0x05C1, 0x0591, 0x1DCE, 0x1AB0, 0x20D0,
             0xFE20, 0x0F39, 0x1039, 0x0670, 0x0651, 0x064B, 0x13A0, 0xAB70, 0x10400, 0x10428, 0x1E900, 0x1E922,
             0xE0001, 0xE0100, 0xFE0F, 0x1F600, 0x1F1E6, 0x1F1EB, 0xFF21, 0xFF41, 0x2160, 0x24B6, 0x1D400]))
        with open(expect + "/fold_str.txt", "w", encoding="utf-8") as f:
            f.write("# random strings and their toNFKC_Casefold by Python (unicodedata %s), seed 29\n"
                    % unicodedata.unidata_version)
            for _ in range(30000):
                s = "".join(chr(rng.choice(pool)) for _ in range(rng.randint(1, 8)))
                f.write("%s;%s\n" % (" ".join("%04X" % ord(c) for c in s), " ".join("%04X" % ord(c) for c in py_fold(s))))
            # and strings of Greek with the iota subscript, where the fold of a text is not that of each code point
            greek = [0x3B1, 0x3B7, 0x3C9, 0x391, 0x399, 0x345, 0x300, 0x301, 0x313, 0x314, 0x342, 0x316, 0x323, 0x1F80,
                     0x1FB3, 0x1FBC, 0x1FC3, 0x1FF3, 0x1F00, 0x1FB4, 0x1F88, 0x37A, 0x1D6A8]
            for _ in range(10000):
                s = "".join(chr(rng.choice(greek)) for _ in range(rng.randint(1, 6)))
                f.write("%s;%s\n" % (" ".join("%04X" % ord(c) for c in s), " ".join("%04X" % ord(c) for c in py_fold(s))))
            # the literal definition (each code point mapped, then NFC) differs from py_fold on such strings
            literal = 0
            rng2 = random.Random(31)
            for _ in range(10000):
                s = "".join(chr(rng2.choice(greek)) for _ in range(rng2.randint(1, 6)))
                lit = unicodedata.normalize("NFC", "".join(chr(y) for c in s for y in nfkc_cf.get(ord(c), [ord(c)])))
                if lit != py_fold(s):
                    literal += 1
            sys.stderr.write("gen.py: %d of 10000 Greek strings fold otherwise by the literal definition\n" % literal)
        sys.stderr.write("gen.py: %s/fold_cp.txt and fold_str.txt written\n" % expect)


HEADER = """(* GENERATED by tools/unicode/gen.py: do not edit; run the script again instead.

   The data of the Unicode Character Database, version 16.0.0 (https://www.unicode.org/Public/16.0.0/ucd/):
   UnicodeData.txt, CaseFolding.txt, DerivedNormalizationProps.txt, DerivedCoreProperties.txt,
   auxiliary/WordBreakProperty.txt and emoji/emoji-data.txt, checked against Python's unicodedata 16.0.0 for every
   code point. Unicode data files are Copyright (c) 1991-2024 Unicode, Inc., under the Unicode License v3
   (https://www.unicode.org/license.txt).

   All the tables are one string of bytes, [data] below in base64 (RFC 4648), decoded once by Analyze on its first
   use; each table is a part of it at a byte offset given here. A per-code-point table is read in three steps: the
   level-2 block of code point c is the w1-byte number at l1 + (c lsr s1) * w1, its level-3 block the w2-byte number
   at l2 + ((block lsl (s1 - s2)) + ((c lsr s2) land (1 lsl (s1 - s2) - 1))) * w2, and its value the w-byte number at
   l3 + ((block lsl s2) + (c land (1 lsl s2 - 1))) * w (numbers big-endian). See tools/unicode/gen.py for the meaning
   of each value. *)

"""


class Blob:
    """the parts of the tables, one after the other, and the constants that locate them"""

    def __init__(self):
        self.data = bytearray()
        self.consts = []

    def const(self, name, value, comment=None):
        self.consts.append((name, value, comment))

    def part(self, name, data, comment):
        self.const(name, len(self.data), comment + " (%d bytes)" % len(data))
        self.data += data

    def ocaml(self):
        out = []
        for name, value, comment in self.consts:
            if comment:
                out.append("(* %s *)\n" % comment)
            out.append("let %s = %d\n" % (name, value))
        out.append("\nlet length = %d\n\n" % len(self.data))
        out.append("let data = %s\n" % literal(base64.b64encode(bytes(self.data))))
        return "".join(out)


def literal(data):
    """an OCaml string literal of base64 text, cut into lines with backslash-newline"""
    text = data.decode("ascii")
    width = 112
    lines = [text[k:k + width] for k in range(0, len(text), width)]
    return '"' + "\\\n  ".join(lines) + '"'


def number(v, width):
    return v.to_bytes(width, "big")


def three_level(blob, name, values, width):
    """values (one per code point) as three levels of deduplicated blocks, with the shifts that make it smallest"""
    best = None
    for s2 in range(3, 9):
        size3 = 1 << s2
        ids3 = {}
        level3 = bytearray()
        mid = []
        for base in range(0, NCP, size3):
            chunk = tuple(values[base:base + size3])
            k = ids3.get(chunk)
            if k is None:
                k = ids3[chunk] = len(ids3)
                for v in chunk:
                    level3 += number(v, width)
            mid.append(k)
        w2 = 1 if len(ids3) <= 256 else 2
        for s1 in range(s2 + 1, 17):
            size2 = 1 << (s1 - s2)
            ids2 = {}
            level2 = bytearray()
            level1 = []
            for base in range(0, len(mid), size2):
                chunk = tuple(mid[base:base + size2])
                k = ids2.get(chunk)
                if k is None:
                    k = ids2[chunk] = len(ids2)
                    for v in chunk:
                        level2 += number(v, w2)
                level1.append(k)
            w1 = 1 if len(ids2) <= 256 else 2
            l1 = bytearray()
            for k in level1:
                l1 += number(k, w1)
            total = len(l1) + len(level2) + len(level3)
            if best is None or total < best[0]:
                best = (total, s1, s2, w1, w2, l1, level2, level3)
    total, s1, s2, w1, w2, l1, level2, level3 = best
    blob.const(name + "_s1", s1, "%s: %d bytes in three levels" % (name, total))
    blob.const(name + "_s2", s2)
    blob.const(name + "_w1", w1)
    blob.const(name + "_w2", w2)
    blob.const(name + "_w", width)
    blob.part(name + "_l1", l1, name + ", level 1")
    blob.part(name + "_l2", level2, name + ", level 2")
    blob.part(name + "_l3", level3, name + ", level 3")


def mapping(blob, name, entries):
    """a code point -> code points map. The 16-bit value of a code point c is 0 when c has no entry; 0x4000 when c
    maps to nothing (it is removed); v in 1 .. 0x7fff when c maps to the one code point c + v - 0x4000; 0x8000 lor k
    for k < 0x4000 when c maps to the one code point single(k), the 3-byte number at singles + 3k; 0xc000 lor k when
    it maps to entry k, the code points data[off(k) .. off(k + 1)) (3 bytes each), off(k) the 16-bit number at
    offsets + 2k."""
    value = [0] * NCP
    singles = bytearray()
    offsets = bytearray()
    data = bytearray()
    n = 0
    k = 0
    for cp in sorted(entries):
        m = entries[cp]
        if not m:
            value[cp] = 0x4000
        elif len(m) == 1 and -0x3fff <= m[0] - cp <= 0x3fff and m[0] != cp:
            value[cp] = m[0] - cp + 0x4000
        elif len(m) == 1:
            value[cp] = 0x8000 | (len(singles) // 3)
            singles += number(m[0], 3)
        else:
            value[cp] = 0xc000 | k
            offsets += number(n, 2)
            for x in m:
                data += number(x, 3)
                n += 1
            k += 1
    offsets += number(n, 2)
    if k >= 0x4000 or len(singles) // 3 >= 0x4000 or n >= 0x10000:
        die("too many entries in %s" % name)
    three_level(blob, name, value, 2)
    blob.part(name + "_singles", singles, name + ": the code point of each single entry, 3 bytes")
    blob.part(name + "_offsets", offsets, name + ": the first code point of each entry in its data, 2 bytes")
    blob.part(name + "_data", data, name + ": the code points of the entries, 3 bytes each")


if __name__ == "__main__":
    main()
