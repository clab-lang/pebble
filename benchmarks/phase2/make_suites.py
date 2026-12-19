"""Generate version-1 Pebble suites using an independent Python oracle."""
import argparse
import json
import random

OPS = {
    "sort": sorted, "sort_desc": lambda xs: sorted(xs, reverse=True),
    "reverse": lambda xs: list(reversed(xs)),
    "unique": lambda xs: list(dict.fromkeys(xs)),
    "positive": lambda xs: [x for x in xs if x > 0],
    "negative": lambda xs: [x for x in xs if x < 0],
    "nonzero": lambda xs: [x for x in xs if x],
    "odd": lambda xs: [x for x in xs if x % 2],
    "even": lambda xs: [x for x in xs if not x % 2],
    "abs": lambda xs: list(map(abs, xs)),
    "negate": lambda xs: [-x for x in xs],
    "double": lambda xs: [2 * x for x in xs],
    "increment": lambda xs: [x + 1 for x in xs],
    "square": lambda xs: [x ** 2 for x in xs],
    "sum": sum, "count": len,
    "min": min, "max": max,
}

VALIDATION = [
    ("minimum-even", "Find the smallest even integer.", "even min", [0, 2]),
    ("rounded-count", "Count the distinct positive numbers.", "positive unique count", []),
    ("signed-order", "Remove zeroes, negate the remaining values, then sort ascending.", "nonzero negate sort", []),
    ("last-firsts", "Reverse the input and keep the first occurrence of each remaining value.", "reverse unique", []),
    ("largest-magnitudes", "Return the two largest unique absolute values in descending order.", "abs unique sort_desc take:2", []),
    ("shifted-odds", "Increment every integer and retain odd results in input order.", "increment odd", []),
    ("double-positives", "Double the positive inputs, keeping duplicates and order.", "positive double", []),
    ("negatives-total", "Return the sum of the negative inputs.", "negative sum", []),
]

EVALUATION = [
    ("positive-total", "Sum the positive values.", "positive sum", []),
    ("last-even", "Return up to three even items scanning from the end.", "even reverse take:3", []),
    ("negative-squares", "Square negative values and sort the squares descending.", "negative square sort_desc", []),
    ("positive-distinct-skip", "Sort unique positive values ascending, then discard the first two.", "positive unique sort drop:2", []),
    ("nonzero-double", "Remove zeroes and double the rest.", "nonzero double", []),
    ("odd-magnitudes", "Find the maximum absolute value among odd integers.", "odd abs max", [1, -3]),
    ("sort-then-skip", "Sort ascending, drop the first integer and keep the next three.", "sort drop:1 take:3", []),
    ("even-count", "Count even values, including zero and duplicates.", "even count", []),
    ("negated-positives", "Negate the positive integers and list the results in reverse input order.", "positive negate reverse", []),
    ("square-sum", "Return the sum of all squared integers.", "square sum", []),
    ("distinct-negatives", "Count unique negative integers.", "negative unique count", []),
    ("signed-min", "Negate each number and return the minimum of the results.", "negate min", [1]),
    ("next-short", "Add one to all values and keep the first four results.", "increment take:4", []),
    ("odd-sum", "Sum the odd integers, including negative ones.", "odd sum", []),
    ("even-second", "Sort even numbers descending, discard the largest and return up to three remaining values.", "even sort_desc drop:1 take:3", []),
    ("reverse-positive", "Read from the end and keep only positive integers.", "reverse positive", []),
    ("abs-skip", "Take absolute values, discard the first item and then sort ascending.", "abs drop:1 sort", []),
    ("unique-even-square", "Square the unique even values and remove duplicate squares, preserving order.", "even unique square unique", []),
    ("positive-max", "Return the largest positive integer.", "positive max", [2, 4]),
    ("leading-unique", "Keep the first four distinct numbers in their encounter order.", "unique take:4", []),
    ("negative-ascending", "Keep negative values and sort them in descending order.", "negative sort_desc", []),
    ("magnitude-total", "Sum the absolute values of the input.", "abs sum", []),
    ("inverted-odd", "Negate the odd inputs and sort them ascending.", "odd negate sort", []),
    ("skip-first", "Remove the first two inputs and reverse what remains.", "drop:2 reverse", []),
]

def oracle(source, program):
    values = list(source)
    for step in program.split():
        name, separator, argument = step.partition(":")
        if separator:
            values = values[:int(argument)] if name == "take" else values[int(argument):]
        else:
            values = OPS[name](values)
    return values

def fixture(partition, seed):
    rng = random.Random(seed)
    definitions = VALIDATION if partition == "validation" else EVALUATION
    tasks = []
    for name, objective, program, anchor in definitions:
        public, holdout, seen = [], [], set()
        public_lengths = [11, 9, 12, 7]
        hidden_lengths = [len(anchor), 3, 16, 8, 2, 9, 13, 10]
        for target, lengths in ((public, public_lengths), (holdout, hidden_lengths)):
            for length in lengths:
                values = anchor + [rng.randint(-8, 8) for _ in range(max(0, length - len(anchor)))]
                while tuple(values) in seen:
                    values.append(rng.randint(-8, 8))
                seen.add(tuple(values))
                target.append({"input": values, "expected": oracle(values, program)})
        tasks.append({"id": partition + "-" + name, "objective": objective,
                      "examples": public, "holdout": holdout})
    return {"version": 1, "tasks": tasks}

if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("partition", choices=["validation", "evaluation"])
    parser.add_argument("--seed", required=True, type=int)
    args = parser.parse_args()
    print(json.dumps(fixture(args.partition, args.seed), indent=2))
