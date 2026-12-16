#!/usr/bin/env python3
"""Generate the shaper's stress corpora (lib/shape/testdata/corpus/
stress-<script>.txt): random but well-formed-ish syllable sequences per
Brahmic / Southeast Asian script, built from the Unicode Indic syllabic
categories, to exercise conjunct chains, reph, nuktas, split and pre-base
vowels, modifiers, ZWJ/ZWNJ and the occasional broken cluster far beyond
what a word list reaches. Deterministic (seeded); rerun only to change
the corpus, then tools/shape-expect.sh. Usage: shape-stress.py [ucd-dir]"""
import os, random, sys

UCD = sys.argv[1] if len(sys.argv) > 1 else "/usr/share/unicode-data"
OUT = os.path.join(os.path.dirname(__file__), "..", "lib", "shape", "testdata", "corpus")

# script: (block start, block end, virama, ra or None)
SCRIPTS = {
    "devanagari": (0x0900, 0x097F, 0x094D, 0x0930),
    "bengali": (0x0980, 0x09FF, 0x09CD, 0x09B0),
    "gurmukhi": (0x0A00, 0x0A7F, 0x0A4D, None),
    "gujarati": (0x0A80, 0x0AFF, 0x0ACD, 0x0AB0),
    "oriya": (0x0B00, 0x0B7F, 0x0B4D, 0x0B30),
    "tamil": (0x0B80, 0x0BFF, 0x0BCD, 0x0BB0),
    "telugu": (0x0C00, 0x0C7F, 0x0C4D, 0x0C30),
    "kannada": (0x0C80, 0x0CFF, 0x0CCD, 0x0CB0),
    "malayalam": (0x0D00, 0x0D7F, 0x0D4D, 0x0D30),
    "sinhala": (0x0D80, 0x0DFF, 0x0DCA, 0x0DBB),
    "khmer": (0x1780, 0x17FF, 0x17D2, 0x179A),
    "myanmar": (0x1000, 0x109F, 0x1039, 0x101B),
    "meeteimayek": (0xABC0, 0xABFF, 0xABED, None),
}

# Scripts that stack by subjoined letters or write a visible virama, made
# by `stacked` (a draw of their own, so the corpora above stay as they are).
STACKED = {
    "tibetan": (0x0F00, 0x0FFF, None),
    "syloti": (0xA800, 0xA82F, 0xA806),
}


def stacked(name, lo, hi, virama, isc, ok):
    """Consonant + subjoined letters (Tibetan) or + virama + consonant
    (Syloti Nagri's hasanta), up to two vowel signs, then modifiers:
    bindu, visarga, nukta, syllable modifiers, the pure killer; every
    40th line starts with a vowel sign (broken)."""
    rnd = random.Random(name)
    by = {}
    for c in range(lo, hi + 1):
        if c in ok and c in isc:
            by.setdefault(isc[c], []).append(c)
    C = by.get("Consonant", [])
    V = by.get("Vowel_Independent", [])
    M = by.get("Vowel_Dependent", [])
    SUB = by.get("Consonant_Subjoined", [])
    MOD = by.get("Bindu", []) + by.get("Visarga", []) + by.get("Syllable_Modifier", []) + by.get("Pure_Killer", []) + by.get("Nukta", [])
    lines = []
    for i in range(160):
        word = []
        for _ in range(rnd.randint(1, 3)):
            if V and rnd.random() < 0.08:
                syl = [rnd.choice(V)]
            else:
                syl = [rnd.choice(C)]
                if SUB:
                    syl += [rnd.choice(SUB) for _ in range(rnd.choice([0, 1, 1, 2]))]
                if virama:
                    for _ in range(rnd.choice([0, 0, 1])):
                        syl += [virama, rnd.choice(C)]
            if M and rnd.random() < 0.6:
                syl += [rnd.choice(M) for _ in range(rnd.choice([1, 1, 1, 2]))]
            if MOD and rnd.random() < 0.25:
                syl.append(rnd.choice(MOD))
            if virama and rnd.random() < 0.05:
                syl.append(virama)
            word += syl
            if name == "tibetan" and rnd.random() < 0.5:
                word.append(0x0F0B)  # tsheg
        if i % 40 == 39 and M:
            word = [rnd.choice(M)] + word
        lines.append("".join(chr(c) for c in word))
    return lines


def load(name):
    cats = {}
    for line in open(os.path.join(UCD, name), encoding="utf-8"):
        line = line.split("#")[0].strip()
        if not line:
            continue
        r, v = [x.strip() for x in line.split(";")[:2]]
        lo, _, hi = r.partition("..")
        lo = int(lo, 16)
        hi = int(hi, 16) if hi else lo
        for c in range(lo, hi + 1):
            cats[c] = v
    return cats


def assigned():
    """Assigned code points, less those new in Unicode 18.0 (the oracle,
    HarfBuzz 12.3.2, does not know them yet)."""
    s = set()
    for line in open(os.path.join(UCD, "UnicodeData.txt"), encoding="utf-8"):
        s.add(int(line.split(";")[0], 16))
    for c, age in load("DerivedAge.txt").items():
        if age == "18.0":
            s.discard(c)
    return s


def main():
    isc = load("IndicSyllabicCategory.txt")
    ok = assigned()
    for name, (lo, hi, virama, ra) in SCRIPTS.items():
        rnd = random.Random(name)
        by = {}
        for c in range(lo, hi + 1):
            if c in ok and c in isc:
                by.setdefault(isc[c], []).append(c)
        C = by.get("Consonant", [])
        V = by.get("Vowel_Independent", [])
        M = by.get("Vowel_Dependent", [])
        N = by.get("Nukta", [])
        SM = by.get("Bindu", []) + by.get("Visarga", [])
        MED = by.get("Consonant_Medial", [])
        lines = []
        for i in range(160):
            word = []
            for _ in range(rnd.randint(1, 3)):
                syl = []
                kind = rnd.random()
                if kind < 0.08 and V:
                    syl.append(rnd.choice(V))
                else:
                    if ra and rnd.random() < 0.15:
                        syl += [ra, virama]
                    for _ in range(rnd.choice([0, 0, 1, 1, 2])):
                        syl.append(rnd.choice(C))
                        if N and rnd.random() < 0.1:
                            syl.append(rnd.choice(N))
                        syl.append(virama)
                        j = rnd.random()
                        if j < 0.06:
                            syl.append(0x200D)
                        elif j < 0.1:
                            syl.append(0x200C)
                    syl.append(rnd.choice(C))
                    if N and rnd.random() < 0.15:
                        syl.append(rnd.choice(N))
                    if MED and rnd.random() < 0.4:
                        syl += sorted(rnd.sample(MED, rnd.randint(1, min(2, len(MED)))))
                if M and rnd.random() < 0.6:
                    syl.append(rnd.choice(M))
                if SM and rnd.random() < 0.2:
                    syl.append(rnd.choice(SM))
                if rnd.random() < 0.05:
                    syl.append(virama)
                word += syl
            if i % 40 == 39 and M:
                word = [rnd.choice(M)] + word  # a broken cluster
            lines.append("".join(chr(c) for c in word))
        path = os.path.join(OUT, "stress-%s.txt" % name)
        with open(path, "w", encoding="utf-8") as f:
            f.write("# Generated by tools/shape-stress.py (seed: the script name): random\n")
            f.write("# syllable sequences, some malformed on purpose. Do not edit by hand.\n")
            f.write("\n".join(lines) + "\n")
        print("shape-stress:", name, len(lines))
    for name, (lo, hi, virama) in STACKED.items():
        lines = stacked(name, lo, hi, virama, isc, ok)
        path = os.path.join(OUT, "stress-%s.txt" % name)
        with open(path, "w", encoding="utf-8") as f:
            f.write("# Generated by tools/shape-stress.py (seed: the script name): random\n")
            f.write("# syllable sequences, some malformed on purpose. Do not edit by hand.\n")
            f.write("\n".join(lines) + "\n")
        print("shape-stress:", name, len(lines))


main()
