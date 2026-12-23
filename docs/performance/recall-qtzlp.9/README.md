# Full index trials · louiselm-recall-qtzlp.9

[Protocol and results](../recall-ledger.md)
cover the 2 of 3 passes used. Both started from an unmodified archive
of `8379381f`. Lower full index time wins if the sample median improves
by more than 5% and the baseline range, and corpus, scores and resources
hold. Neither candidate qualified.

| Build | Only change | Focused tests | All tests | fmt, Clippy, rustdoc |
| --- | --- | ---: | ---: | --- |
| Base | None | Included in suite | 82 | Pass |
| Pass 1 | Defer FTS construction | 27 | 82 | Pass after extracting the import loop |
| Pass 2 | Trigram automerge 8 | 27 | 82 | Pass |
| Final main at `f083e189` | Concurrent search and append work included | Included in suite | 84 | Pass |

From `usage-cli` run the following gates.

```sh
cargo test --locked --test recall --test recall_measure
cargo fmt --check
cargo clippy --all-targets --all-features --locked -- -D warnings
cargo test --all-features --locked
RUSTDOCFLAGS='-D warnings' cargo doc --no-deps --all-features --locked
```

The [sample file](samples.csv) records the first generation, excluding the append
probe. Scores are from the same corpus after probe removal. Empty scores
mean the subset was only used for timing and identity checks.
[Profile](profile.csv) lists microseconds in processing order for the
24-file sample. The final row measures mirror refresh and generation
advance once for the import.
