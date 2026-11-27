# fetch_gse.R

Turn a GEO series accession into two files: uniformly-processed counts, and one
markdown brief carrying every dataset- and sample-level fact needed to write the
analysis.

```bash
Rscript R/fetch_gse.R GSE98386 human            # -> GSE/GSE98386/
Rscript R/fetch_gse.R GSE100356 mouse out/dir   # -> out/dir/
```

| arg | | |
|---|---|---|
| `GSE_ID` | required | GEO series accession, e.g. `GSE98386` |
| `organism` | optional | `human` or `mouse` (default `human`) |
| `output_dir` | optional | default `GSE/<GSE_ID>` |

## Outputs

- **`<GSE>_counts.csv`** — raw integer counts, Ensembl gene IDs × samples.
  Duplicate gene IDs summed. Not normalised, not filtered: feed straight to
  DESeq2 / edgeR / limma-voom.
- **`<GSE>.md`** — the brief (below).
- **`<GSE>_series_matrix.txt.gz`** — cached GEO download. Delete to force a
  refresh if the GEO record changes; the cache never expires on its own.

## Why counts come from ARCHS4

GEO hosts no processed counts for most RNA-seq series — the series matrix table
is empty and values live in submitter-supplied supplementary files with no
common format. ARCHS4 reprocesses raw reads through one pipeline, so samples are
comparable within *and across* series. GEO supplies the metadata, which is the
one thing it serves reliably here.

Requires the ARCHS4 HDF5 files (~50 GB each); set `ARCHS4_DIR` at the top of the
script. Deps: `rhdf5`, `GEOquery`, `Biobase`.

## What the brief contains

Written to be handed to an LLM, so it front-loads the things a model gets wrong.

- **Study** — title, abstract, overall design, platform, PubMed.
- **Counts** — dimensions, ID space, and that they are raw integers.
- **Design factors** — every GEO characteristic plus technical fields, split
  into *varies* (candidate model terms, with level counts), *constant* (cannot
  be a model term), and *unique per sample* (identifiers).
- **Factor relationships** — a cross-tab per factor pair, classified `ALIASED` /
  `NESTED` / `orthogonal` / `crossed` / `incomplete`. This answers "can both go
  in the model?", which a factor list alone cannot.
- **Blocking / pairing** — explicit repeated-measures fields, plus a heuristic
  that infers subject grouping from sample titles.
- **QC** — library sizes, genes detected, low-depth and scRNA-seq warnings.
- **Samples** — a runnable R block that loads the counts, builds a `colData`,
  and asserts the two align.

## Design notes

Things that are easy to get wrong, and how this handles them.

**Joined on GSM accession, never on title.** Titles are not keys. Matching on
them partially succeeds — you get a subset that still looks like success while
the metadata no longer lines up with the counts columns. The script hard-errors
instead of emitting a misaligned design table.

**Absence is a level.** Submitters routinely annotate only the treated arm and
leave controls blank. Dropping those as `NA` collapses a real two-group design
into a constant and loses it entirely, so blanks become an explicit
`not_specified` level — flagged in the brief, since GEO's silence is not a zero.

**Every characteristic is read.** GEO spreads N characteristics across
`characteristics_ch1`, `characteristics_ch1.1`, … `.N-1`. Reading only the first
keeps whichever field the submitter listed first and silently drops the rest.

**`ALIASED` is not always a confound.** `source_name` usually just restates the
biological factor. That is mathematically identical to a real confound, so the
brief reports the structure and makes the reader supply the meaning.

**Reported factors are candidates.** A field that varies need not be of
interest — sequencing batch is a covariate, not a contrast.

## Tests

```bash
Rscript R/fetch_gse.R GSE98386 human /tmp/t
Rscript R/test_fetch_gse.R /tmp/t GSE98386 40
```

The test extracts the R block from the generated `.md` and **executes** it, then
asserts the resulting `colData` aligns with the counts matrix. The contract is
"the brief is usable", not "the script exited 0".

Validated on 20 series (18 human, 2 mouse) spanning n=1 to n=188, SuperSeries,
compound `series_id`, and controls annotated only by omission.
