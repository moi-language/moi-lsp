# Interactive performance and correctness

Tracking [#20](https://github.com/moislang/moi-lsp/issues/20). Run
`python3 tests/performance.py /absolute/path/to/server` from the same
checkout for each binary. The client times complete stdio round trips
and checks document versions and response identifiers. Compare digests
only within a single workspace, because results can contain file URIs.

## Development measurements on macOS arm64

The local baseline included enum, primitive completion and run lens
changes before the request caches and edit batching. The candidate also
included the indexed integer store optimization in
[Moil 783c74b](https://github.com/moislang/moil/commit/783c74b).
Both used analysis sources from Moil 8e0044b. This measures the combined
change. The baseline was an intermediate build without its own Git revision.
These are exploratory results with varying host load.

| Round | Interactive total before / after (ms) | Open before / after (ms) | Letter with completion before / after (ms) | Burst before / after (ms) |
|---|---:|---:|---:|---:|
| 1 | 5475.41 / 524.14 | 2482.70 / 3169.37 | 56.89 / 36.51 | 41.73 / 4.41 |
| 2 | 8478.25 / 688.98 | 4251.89 / 2793.15 | 145.07 / 62.54 | 96.70 / 8.18 |
| 3 | 8577.63 / 6065.54 | 7665.03 / 8984.52 | 84.79 / 243.61 | 56.55 / 15.49 |

The interactive total sums 68 measured operations including repeated
queries and excludes opening. The two typing columns report medians.
Round 2 ran the candidate first. All eleven result digests matched in
round 1. Repeated queries benefit from one cached result per operation.
The comment edit preserves the entire code prefix and does not represent
arbitrary source changes. A burst contains seven changes in a single write.
An intervening request forces the preceding changes to be analyzed first.

Burst improvement exceeded 3x in each pair. The total and single-letter
results do not establish a consistent 3x improvement. Cold opening and
single-letter completion still need work. Repeat on an idle host with
pinned builds before qualification. RSS and allocation counts were not measured.

## Integrated compiler repeat on Darwin 25.5.0 arm64

Rebuilt 09f4633 with [Moil aac5763](https://github.com/moislang/moil/commit/aac5763)
and its analysis sources. All 633 protocol checks passed. The baseline
is the same intermediate binary described above. All eleven response
digests matched in each pair. The candidate ran first in the second pair.

| Pair | Interactive total before / after (ms) | Open before / after (ms) | Letter with completion before / after (ms) | Burst before / after (ms) |
|---|---:|---:|---:|---:|
| 1 | 5143.64 / 562.70 | 4619.91 / 2393.65 | 69.51 / 45.38 | 41.38 / 4.31 |
| 2 | 5616.35 / 545.07 | 5064.35 / 2655.36 | 51.19 / 31.50 | 30.01 / 3.41 |
| 3 | 4743.08 / 647.15 | 3127.92 / 1996.69 | 48.89 / 39.53 | 31.93 / 4.41 |

Ratios of medians were 9.14× for all 68 interactive requests, 1.93×
for opening, 1.29× for a single letter with completion and 7.41× for
a burst. Three pairs provide exploratory evidence only. The single edit
and startup targets remain open. These numbers include compiler changes.

Executable SHA-256 values follow.

```text
baseline 674f7e543c4e913170a1910e20a1a27c85a71d96e3409fcc25969f65e010cf1f
candidate af762ece6ffe5ff61e0396189a33ce90b888ecbddce6caee8db1cb5edd96b501
```
