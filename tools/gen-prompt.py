#!/usr/bin/env python3
"""Synthesize a long prompt for decode benchmarks.

The point is volume and token distribution, not language: a stable stream of
English-shaped text exercises the same prefill/decode machinery as a real
document, while a seeded generator makes runs reproducible and guarantees the
prompt contains no personal data. Sentences are drawn from templates over a
word pool, so large verbatim substrings do not recur (which would let an
n-gram drafter replay a cached continuation and time a warm prompt as a cold
one). Token counts are approximate: 4 characters per token for prose.

Usage: gen-prompt.py --tokens 25000 [--seed 1] --out FILE
"""
import argparse
import random

NOUNS = """archivist harbour current ledger furnace plateau orbit harvest culvert
quarry meadow anchor corridor telescope orchard boiler signal ravine depot loom
cistern rampart collier switchyard glade millrace trestle observatory ferryway
saltmarsh kiln aqueduct foundry causeway lockgate belvedere solarium windbreak
headrace tailrace granary roastery printshop glasshouse semaphore""".split()

ADJS = """quiet cold tall worn salt bright hollow narrow steep dark green old
iron glass white rough dry deep slow wide low fresh sharp warm still pale
stone timber copper silver black grey blue amber""".split()

VERBS = """carries feeds drains bears turns lifts holds warms cools guides counts
measures maps charts records drives winds floods dries shades raises slows
settles clears returns extends repeats absorbs relays adjusts keeps""".split()

ADVS = """slowly quietly again nightly briefly carefully mostly gently daily
roughly loudly softly evenly sharply seldom jointly""".split()

MONTHS = "January February March April May June July August September October November December".split()

# Each template is a complete sentence; the fillers are drawn fresh per use, so
# two runs of the same template share only their short boilerplate scaffolding.
TEMPLATES = [
    "the {adj} {n1} of the {n2} was {adv} inspected after {num} readings were logged on {day} {month}.",
    "the {adj} {n3} upstream of the {n4} {verb} the {adj2} {n5} {adv2}.",
    "notes on the {n6}: pressure rises when the {n7} is {adv2} engaged and the {adj3} {n8} dries {adv}.",
    "the logbook entry for {day} of {month} {year} lists {num2} readings taken at the {adj} {n9}.",
    "engineers rebuilt the {adj} {n1} near the {n2} twice since {year}, and the {n3} was {adv} recalibrated.",
    "when the {n4} is {adv2} engaged the {adj} {n5} settles within a season, the {n6} of the {adj2} {n7} reports {num}.",
    "a {adj} {n8} of the {n9} carries the {adj2} signal {adv2}; the {n1} keeps {num2} such lines.",
    "by {day} {month} the {adj} {n2} had {verb} the {n3} for {num} {adv} hours and the {adj2} {n4} was {adv2} closed.",
    "the {adj} {n5} feeds the {n6} {adv}; the {adj2} {n7} beyond the {n8} drains {adv2} toward the {n9}.",
    "the {n1} at the {adj} {n2} turns {adv2}, and every {num2} {adv} {n3} of the {n4} reports the same {adj3} reading.",
]


def sentence(rng):
    if rng.random() < 0.45:  # a plain declarative, no template
        subj = f"the {rng.choice(ADJS)} {rng.choice(NOUNS)}"
        verb = rng.choice(VERBS)
        obj = f"the {rng.choice(ADJS)} {rng.choice(NOUNS)}"
        tail = f" {rng.choice(ADVS)}" if rng.random() < 0.3 else ""
        text = f"{subj} {verb} {obj}{tail}"
    else:
        f = dict(
            n1=rng.choice(NOUNS), n2=rng.choice(NOUNS), n3=rng.choice(NOUNS),
            n4=rng.choice(NOUNS), n5=rng.choice(NOUNS), n6=rng.choice(NOUNS),
            n7=rng.choice(NOUNS), n8=rng.choice(NOUNS), n9=rng.choice(NOUNS),
            adj=rng.choice(ADJS), adj2=rng.choice(ADJS), adj3=rng.choice(ADJS),
            adv=rng.choice(ADVS), adv2=rng.choice(ADVS), verb=rng.choice(VERBS),
            day=rng.randint(1, 28), month=rng.choice(MONTHS),
            year=rng.randint(1901, 2025), num=rng.randint(10, 900),
            num2=rng.randint(10, 900))
        text = rng.choice(TEMPLATES).format(**f)
    if not text.endswith("."):
        text += "."
    return text[0].upper() + text[1:]


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--tokens", type=int, required=True, help="target prompt size in tokens")
    ap.add_argument("--seed", type=int, default=1, help="seed (same seed, same prompt)")
    ap.add_argument("--out", required=True)
    args = ap.parse_args()

    rng = random.Random(args.seed)
    target_chars = int(args.tokens * 4)  # prose runs about 4 chars per token
    parts, total = [], 0
    while total < target_chars:
        para = " ".join(sentence(rng) for _ in range(rng.randint(4, 9)))
        parts.append(para)
        total += len(para) + 2
    text = "\n\n".join(parts) + "\n"
    with open(args.out, "w", encoding="utf-8") as fh:
        fh.write(text)
    est = len(text) // 4
    print(f"generated {len(text)} chars (~{est} tokens), seed={args.seed} -> {args.out}")


if __name__ == "__main__":
    main()
