# Changelog

All notable changes to Evo-SHAVE are documented here.  
Format follows [Keep a Changelog](https://keepachangelog.com/en/1.0.0/).

---

## [V9.2026.12.05] - 2026-12-05

### Changed

#### Picard environment pinned to 3.3.0 (`workflow/envs/picard-3.3.0.yaml`)

`picard-3.2.yaml` declared `picard` with no version pin and drifted to 3.3.0 on linux-64 while its osx-64 pin file still carried 3.2.0 — the two platforms silently ran different Picards. Picard 3.3.0 removed the legacy `KEY=value` command-line syntax (and renamed `CreateSequenceDictionary`'s output option to `OUTPUT`), so any rule written for 3.2 could break on a fresh env build. The env is now renamed to `picard-3.3.0.yaml`, pins `picard=3.3.0`, and both pin files carry the same noarch 3.3.0 build. The `create_reference_dict` rule uses the short forms `-R`/`-O`, which 3.3.0 accepts.

---

## [V9.2026.12.04] - 2026-12-04

### Fixed

#### `bwa_mem` — aligner invoked by absolute path (bwa-mem2/bwa-mem3 launcher fails on long PATH)

The bwa-mem2/bwa-mem3 `runsimd` launcher aborts with `ERROR: prefix is too long!` when invoked by bare name (normal shell behavior: argv[0] without a slash) while `PATH` exceeds ~4087 characters. Its Intel safe_str_lib `strncpy_s` hard-fails for `destsz >= 4097` (PATH length + 10), so the launcher's PATH search silently fails. With a conda environment activated on the local Mac (PATH ≈ 4700 chars), every `bwa_mem` job failed before running. The rule now resolves the aligner with `$(command -v …)`, which routes the launcher through its absolute-path branch (unaffected). Manual `bwa-mem2 index` calls are affected the same way on long-PATH machines — use the absolute path (see note in `workflow/rules/bwa.smk`). Upstream: bwa-mem2/bwa-mem2#224.

### Added

#### Configurable read aligner (`aligner:` in config/config.yaml)

The `bwa_mem` rule now supports three aligners, selected with `aligner: "bwa-mem"` (default, unchanged behavior), `aligner: "bwa-mem2"`, or `aligner: "bwa-mem3"`:

- **bwa-mem2 2.3** — C++ rewrite of bwa-mem, ~1.3–3.1x faster, identical alignments (v2.3 fixes a seeding-kernel memory crash).
- **bwa-mem3 0.18.0** — derived from bwa-mem2 (fg-labs), up to ~6–8x faster than bwa-mem on whole-genome data, drop-in bwa-mem CLI.

All three share the same bwa-mem command line (`-M -T 0 -t -R`) and write SAM to the same Picard SortSam pipe, so downstream rules, resources and outputs are unchanged. New conda environments `workflow/envs/bwa-mem2.yaml` and `workflow/envs/bwa-mem3.yaml` (each with picard for the SortSam step).

The three index formats are **not interchangeable**: each aligner needs its own index built next to the reference FASTA (`bwa index` / `bwa-mem2 index` / `bwa-mem3 index`). A bwa-mem2 index also works as-is for bwa-mem3. An unknown `aligner` value fails at parse time with the list of valid choices.

#### Automatic reference preparation (`build_aligner_index`, `create_reference_dict`)

The aligner index files and the GATK sequence dictionary (`.dict`) are now rule outputs: when they already exist next to the reference the rules are skipped, when they are missing (new reference, or switch of `aligner:`) the first run builds them before any `bwa_mem` / GATK job. Both rules are wildcard-free (single reference → single job, no race at any cluster scale).

The one file the pipeline still cannot build is the reference `.fai`: it is read at parse time to auto-detect chromosomes (`chromosomes.auto: true`), so it must exist before snakemake starts (`samtools faidx <ref>`). A missing `.fai` now fails with an explicit message instead of a raw traceback.

---

## [V9.2026.11.26] - 2026-11-26

### Added

#### `transfer_results.sh` — resumable results transfer script

The post-run archiving script (referenced in the README "Post-run tools" section but previously untracked) is now version-controlled. It transfers pipeline results to a dated archive in `config.transfer.results_dir`, verifies checksums, then cleans the pipeline. It is resume-safe: after an interrupted transfer (killed srun/sbatch job), a re-run compares source and destination with checksums, logs a per-target plan of what is still missing, and sends only the remainder into the same destination. Completed archives are marked with a `.transfer_complete` file; a re-run against a completed archive starts a fresh timestamped destination instead of reopening it.

### Changed

#### `transfer_results.sh` — fast, cross-day resume (rewrite of the resume path)

First production run (6.2 TB) showed the old `--checksum`-based plan was
the bottleneck: hashing ~13 GB (source + destination) at ~80 MB/s took
~5.5 h, while the actual transfer of what was pending would have taken
minutes. Two long jobs sat at 0% CPU hashing. The resume path was
rewritten:

- **Destination selection is now resume-aware and works across days.**
  The script scans `results_dir` for this run's dated archives
  (`<run_name>_YYYY-MM-DD*`) and resumes into the newest one without a
  `.transfer_complete` marker — even if the interrupted transfer ended on
  an earlier day. Incomplete archives older than 7 days are left alone
  with a warning (re-opening one from a previous experiment would mix two
  runs' data); a completed archive is never reopened — the re-run gets a
  fresh `_<HHMMSS>`-suffixed destination instead.
- **Plan is stat-only (size+mtime), seconds even for multi-TB targets.**
  An interrupted rsync leaves a missing file or a partial (smaller) one —
  both detected without reading any data. The old plan hashed the entire
  source + destination.
- **Transfer drops `--checksum`.** Size+mtime skip is enough during the
  copy; integrity is guaranteed by the verification gate below.
- **Verification is the single `--checksum` gate, and it runs before
  cleanup.** One full checksum pass over source and destination per run
  (previously the checksum work was spread over plan + transfer). On
  mismatch the script exits 1, preserves the source untouched, and
  reports the exact file(s) to delete from the destination before
  re-running.
- **Empty target directories are first-class plan items** (`cd` lines in
  the rsync plan): an empty dir such as `Cluster_logs/` is created at the
  destination instead of being silently skipped and later flagged as a
  false verification mismatch.
- **The job's own SLURM log is excluded from plan/transfer/verification**
  when run via `sbatch` (`Cluster_logs/*-<jobid>-*.out`/`.err`): it grows
  while the job runs, so comparing it would be a false mismatch, and every
  `sbatch` re-run creates a new one (new job id) — a resume livelock. The
  log is archived by the next run, once stable.

All eight scenarios were validated on the cluster against a simulated
pipeline: fresh run, same-day resume after interruption, cross-day resume
(6-day-old archive), stale archive (> 7 days, not resumed), re-run of a
completed archive (fresh timestamped destination), corrupt destination
file with matching size+mtime (gate exits 1, source preserved), re-run
after cleanup (empty `Cluster_logs` only), and sbatch self-log exclusion.

---

## [V8.2026.11.23] - 2026-11-23

### Added

#### `workflow/rules/gtgvcfs.smk` — `export_gendb_gvcf` rule (GenomicsDB GVCF export workaround)

GATK's GenomicsDB 1.3+ reader leaks memory unboundedly when `GenotypeGVCFs` reads `gendb://` directly (~2 GB per Mb, heap flat, OOM-killed regardless of `-Xmx`) — [broadinstitute/gatk#8989](https://github.com/broadinstitute/gatk/issues/8989). New rule `export_gendb_gvcf` exports the combined GVCF per chromosome from the GenomicsDB via `SelectVariants -V gendb://calls/db.<chrom> -L <chrom>` into a temporary file (`temp:calls/all.<chrom>.gendb.g.vcf.gz`), and `genotype_gvcfs` now reads that exported file instead of `gendb://`. The leak-prone operation — `GenotypeGVCFs` reading `gendb://` directly — is eliminated: the `SelectVariants` export is bounded per chromosome, and `GenotypeGVCFs` now only genotypes from the exported file.

### Changed

#### `workflow/rules/gtgvcfs.smk` — `genotype_gvcfs` input

Input `gvcf` switched from `gendb://calls/db.<chrom>` to the GVCF exported by `export_gendb_gvcf`.

#### Resource profiles — `export_gendb_gvcf` added, `genotype_gvcfs` recalibrated

`profile/cluster/config.yaml`, `profile/local/config.yaml`, `profile/config.yaml`, `profile/hard.yaml`, `profile/cluster/hard.yaml` gain an `export_gendb_gvcf` entry (32 GB floor: the GenomicsDB reader streams the whole chromosome). `genotype_gvcfs` memory is reduced (128000 → 32000 in the `hard` profiles; 16000 floor elsewhere) and runtimes recalibrated (`runtime: attempt * 1440` in `profile/cluster/config.yaml` and `profile/config.yaml`; the `hard` profiles keep `attempt * 2880`). `profile/cluster/config.yaml` also carries accompanying cluster calibrations observed from `sacct`/run data: `bwa_mem` moved to the `long` partition, `qualimap_hc` to `long` with `3 * input.size_mb` memory and `attempt * 7600` runtime, `samtools_stats_HC` runtime ×3, `HaplotypeCaller_wholegenome` runtime ×4, `concat_vcf` runtime 600, and `vcf_stats` moved to `long` with `attempt * 1440` runtime (the `fast` partition's 24 h MaxTime rejects `attempt >= 2`).

---

## [V7.2026.07.06] - 2026-07-06

### Removed

#### `workflow/rules/report_vcf.smk`, `workflow/rules/bcftools_stats.smk` — VCF report and bcftools stats

Removed the R/Rmd-based VCF HTML report (`report_vcf`) and all `bcftools_stats_*`/`bcftools_concat` rules. `multiqc` and `vcf_stats` (vcftools-based per-chrom stats) are unaffected and continue to run. Orphaned files removed alongside: `workflow/envs/bcftools-1.15.1.yaml` (+ pin), `workflow/envs/r.yaml` (+ pins), `workflow/scripts/report_vcf.Rmd`, `workflow/report/report_vcf.rst`.

#### `workflow/rules/ug.smk`, `workflow/rules/rtc.smk`, `workflow/rules/indlr.smk`, `workflow/rules/fixmateinformation.smk`, `workflow/rules/awkforigv.smk`, `workflow/rules/setnmtag.smk` — UnifiedGenotyper/GATK3/indel-realignment path

The legacy UnifiedGenotyper (GATK3) caller and its indel-realignment chain (RealignerTargetCreator, IndelRealigner, the fixmate/sort chain, SetNmMdAndUqTags, the IGV bed-file generator) are removed — HaplotypeCaller is now the pipeline's only caller. `samtools_stats_HC` and `validatesam_HC` were converted from `use rule ... with:` inheritance to standalone rules since their UnifiedGenotyper-only base rules (`samtools_stats`, `validatesam`) no longer exist. `qualimap_ug` is removed; `qualimap_hc` is unaffected. The orphaned `workflow/envs/gatk3.yaml` (+ pins) is removed. `workflow/Snakefile`'s `rule all` and `workflow/rules/multiqc.smk`'s `rule multiqc` are collapsed from a dual-caller branch to a single unconditional body. `config/config.yaml`'s `caller:` key is left in place (unused) but no code reads it any more.

---

## [V6.2026.07.05] - 2026-07-05

### Added

#### `config/config.yaml` — `chromosomes.hc_scatter` toggle

```yaml
chromosomes:
  hc_scatter: true # true = one HaplotypeCaller job per sample per chrom (default, best for few large chromosomes)
                    # false = one HaplotypeCaller job per sample across the whole genome (best for references with many small scaffolds, e.g. hundreds of contigs — avoids per-job scheduling/JVM overhead)
```

References with hundreds of small scaffolds (e.g. `GCA_018104305.1_AalbF3_genomic.fna`, 574 contigs) previously forced HaplotypeCaller to launch 574 jobs per sample, each completing in well under a minute of actual compute — job scheduling and JVM-startup overhead dominated total wall-clock time. Setting `hc_scatter: false` runs HaplotypeCaller once per sample across the whole genome instead, trading away per-contig parallelism for drastically reduced overhead on such references.

#### `workflow/rules/common.smk` — `hc_scatter` flag

`hc_scatter = config["chromosomes"].get("hc_scatter", True)` is resolved once at parse time, following the same pattern as `vcf_output_mode` and `skip_filtering`.

#### `workflow/rules/hc.smk` — `HaplotypeCaller_wholegenome` rule

New rule active when `hc_scatter: false`, wildcarded only by `{sample}` (no `{chrom}`), with no `-L` interval restriction. Produces `calls/{sample}.g.vcf.gz` instead of one `calls/{sample}.{chrom}.g.vcf.gz` per chromosome.

#### `workflow/rules/genomicsdb.smk` and `workflow/Snakefile` — whole-genome wiring

`genomics_db_import`'s input and `rule all`'s HaplotypeCaller targets both branch on `hc_scatter`. In whole-genome mode, `GenomicsDBImport` still runs once per chromosome and imports from the same whole-genome GVCF per sample; its existing `--intervals {chrom}` subsets via the GVCF's tabix index exactly a s before.

#### `profile/local/config.yaml` and `profile/cluster/config.yaml` — resource profile for the new rule

`HaplotypeCaller_wholegenome` gets its own resource entries, sized independently from the existing per-scaffold `HaplotypeCaller` entry (uncalibrated starting point: 16GB / 12h per sample on the cluster profile, to be refined from observed run times).

---

## [V5.2026.06.14] - 2026-06-14

### Added

#### `config/config.yaml` — VCF filtering skip option

```yaml
filtering:
  skip: true   # Set to true for ddRAD-seq (hard filtering thresholds are biologically inappropriate)
```

In ddRAD-seq, reads are generated from enzymatically digested fragments rather than whole-genome sequencing. GATK hard-filtering thresholds (QD, FS, MQ, MQRankSum, ReadPosRankSum) were calibrated for WGS data and systematically flag biologically valid variants in RADseq data. Setting `skip: true` bypasses all hard-filtering steps while keeping all downstream QC rules active.

#### `workflow/rules/common.smk` — `skip_filtering` flag and `get_final_vcf()` helper

- `skip_filtering = config.get("filtering", {}).get("skip", False)` reads the toggle at parse time
- `get_final_vcf(wildcards)` routes downstream rules dynamically: returns the raw VCF path when filtering is skipped, the filtered VCF path otherwise. Handles both HaplotypeCaller and UnifiedGenotyper outputs.

#### `workflow/rules/filter_vcf.smk` — Conditional activation

All 7 filtering rules (`select_snvs`, `select_indels`, `filter_snvs`, `filter_indels`, `select_pass_snvs`, `select_pass_indels`, `merge_filtered_vcf`) are now wrapped in `if not skip_filtering:` and are entirely absent from the DAG when filtering is skipped.

#### `run_shave.sh` — Multi-environment launcher (new file, replaces `Start_shave.sh`)

Single entry point that auto-detects the execution environment at runtime and configures Snakemake accordingly:

| Detection | Environment | Profile | Behaviour |
|---|---|---|---|
| `$SLURM_JOB_ID` set | `cluster` | `profile/cluster` | `--executor slurm --jobs 500`, loads modules |
| `uname -m == arm64` | `local_mac` | `profile/local` | `CONDA_SUBDIR=osx-64`, auto-detects cores |
| otherwise | `local_linux` | `profile/local` | auto-detects cores via `nproc` |

Key features:

- User-tunable header: `LOCAL_CORES_CAP`, `CREATE_ENVS`, `DRY_RUN`
- Preflight checks: Snakemake ≥ 9, conda, graphviz (optional)
- Opportunistic graph generation (dag, rulegraph, filegraph) if `dot` is available
- PATH fix: `$(dirname "${CONDA_EXE}")` is prepended so Snakemake subprocesses always find the correct conda binary
- SBATCH directives at top of file — ignored when run locally with `bash`

#### `profile/cluster/` — Cluster-specific profile (new directory)

`profile/cluster/config.yaml` and `profile/cluster/hard.yaml` extracted from the former `profile/` root. Content unchanged; only the path moves. `run_shave.sh` and `rebuild_conda_env.sh` updated to reference the new path.

#### `profile/local/config.yaml` — Local execution profile (new file)

Minimal profile for local runs:

- `executor: local`, `software-deployment-method: conda`, `conda-frontend: conda`
- `latency-wait: 5`, `retries: 2`, `keep-going: true`
- Per-rule resource overrides for local hardware (HaplotypeCaller, genomics_db_import, genotype_gvcfs, bwa_mem, trimmomatic, fastqc)
- No SLURM directives

#### `requirements.txt` — Python virtual environment specification (new file)

Pinned dependencies for the local `.env`:

```
snakemake>=9.22.0
snakemake-executor-plugin-slurm>=0.4.0
graphviz>=0.20
```

Setup: `python3 -m venv .env && .env/bin/pip install -r requirements.txt`

### Changed

#### `workflow/rules/bcftools_stats.smk` — Conditional rules and dynamic routing

- `bcftools_stats_filtered` (per-chromosome stats on filtered VCF) disabled when `skip_filtering: true`
- `bcftools_concat` and `bcftools_stats_genome` always produce a genome-wide VCF when `skip_filtering: true`, regardless of `vcf_output` mode — the concatenation uses the raw caller output paths directly
- Output filenames reflect the actual content: `all.raw.vcf.gz` / `all.raw.bcftools_stats.txt` when filtering is skipped, `all.filtered.*` otherwise

#### `workflow/rules/vcf_stats.smk` — Dynamic input

VCFtools stats input updated from the hardcoded filtered VCF path to `get_final_vcf(wildcards)`, routing to the correct file depending on `skip_filtering`.

#### `workflow/rules/multiqc.smk` — Conditional bcftools inputs

Two pre-computed lists (`_mqc_bcftools_per_chrom`, `_mqc_bcftools_genome`) replace previously hardcoded filtered paths. Both are empty (or reduced) when `skip_filtering: true`, preventing `MissingInputException` at DAG construction.

#### `workflow/Snakefile` — `rule all` targets updated for skip mode

`_vcf_per_chrom`, `_vcf_merged`, `_bcftools_filtered`, and `_bcftools_genome` pre-computed target lists updated: when `skip_filtering: true`, filtered outputs are removed and replaced by their raw equivalents.

#### `rebuild_conda_env.sh` — Profile path updated

`--workflow-profile profile` → `--workflow-profile profile/cluster` to match the new profile directory layout.

### Fixed

#### `run_shave.sh` — Broken conda binary on Apple Silicon

When mambaforge (x86_64) was present alongside miniconda3 (ARM64), `which conda` could resolve to the broken mambaforge binary. Fixed by prepending `$(dirname "${CONDA_EXE}")` to PATH — `CONDA_EXE` is set by the active conda init block and always points to the correct installation.

---

## [V4.2026.06.05] - 2026-06-05

### Added

#### `workflow/rules/bam_barrier.smk` — Barrier rule before variant calling (new file)

A `localrule` that creates `flags/all_bams_ready.flag` once all per-sample deduplicated BAMs and their indices exist. `HaplotypeCaller` and `unifiedgenotyper` declare this flag as an input, preventing any variant-calling job from being submitted to SLURM before the entire BAM production phase completes. This avoids flooding the `long` partition queue with tens of thousands of jobs while `fast` partition BAM jobs are still pending — the root cause of rapid FairShare depletion.

#### `profile/config.yaml` — Priority directives on BAM-producing rules

`priority:` added to the four BAM-production rules so that Snakemake schedules them preferentially when multiple independent jobs are ready simultaneously:

| Rule | Priority |
|---|---|
| `bwa_mem` | 85 |
| `trimmomatic` | 80 |
| `merge_bams` | 75 |
| `markduplicates_bam` | 70 |
| `all_bams_ready` | — (localrule) |
| `HaplotypeCaller` / `unifiedgenotyper` | 0 (default) |

#### `analyze_efficiency.py` — SLURM job efficiency analyser (new file)

Post-pipeline script that parses `Cluster_logs/*.out` to extract SLURM job IDs and their associated Snakemake rules, queries `sacct` in a single batch call, and produces:

- Per-rule summary table: P50/P95 memory and runtime, CPU efficiency
- Top N memory outliers per rule
- Suggested resource floors for `profile/config.yaml`
- `profile/config_optimized.yaml` with updated floor values and traceability comments

CLI options: `--mem-margin`, `--time-margin`, `--n-outliers`, `--variability-thresh`, `--profile`, `--output`.

#### `analyze_efficiency.sh` — Wrapper for analyze_efficiency.py (new file)

Bash wrapper that loads `module load reportseff/2.7.6` and `module load conda` before calling `analyze_efficiency.py`. Usage: `bash analyze_efficiency.sh Cluster_logs/evoshave-*.out`.

#### `monitor_memory.sh` — Live memory monitoring via sstat (new file)

Polls `sstat` every N seconds during pipeline execution to capture peak `MaxRSS` per running SLURM job. Maps job IDs back to Snakemake rules from the `Cluster_logs/*.out` files. Outputs a TSV (`memory_log.tsv`) for post-run analysis. Required because the cluster does not populate `MaxRSS` in `sacct` — `sstat` must be queried while jobs are running.

Usage: `bash monitor_memory.sh --interval 60 --output memory_log.tsv`

#### `slurm_priority_diagnostic.md` — SLURM priority diagnostic guide (new file)

Reference document covering `squeue`, `sprio`, `sshare`, and `scontrol` commands for diagnosing PENDING jobs. Explains `LevelFS` interpretation, the compound FairShare penalty (account level × user level), and a decision tree for choosing between waiting, switching accounts, or requesting an admin boost.

### Changed

#### `profile/config.yaml` — Runtime floors reduced (calibrated from observed P95 data)

All runtime floors updated from `analyze_efficiency.py` results (run 2026-06-05, P95 × 1.5 margin):

| Rule | Before | After |
|---|---|---|
| `HaplotypeCaller` | `attempt * 180` min | `attempt * 30` min |
| `trimmomatic` | `max(..., 300)` min | `max(..., 30)` min |
| `bwa_mem` | `max(..., 120)` min | `max(..., 30)` min |
| `markduplicates_bam` | `max(..., 120)` min | `max(..., 20)` min |
| `samtools_index` | `max(..., 120)` min | `max(..., 15)` min |
| `samtools_stats_HC` | `attempt * 120` min | `attempt * 20` min |
| `qualimap_hc` | `attempt * 720` min | `attempt * 30` min |
| `validatesam_HC` | `max(..., 60)` min | `max(..., 15)` min |
| `genomics_db_import` | `attempt * 14400` min | `attempt * 720` min |
| `genotype_gvcfs` | `attempt * 2880` min | `attempt * 360` min |

#### `profile/config.yaml` — Memory floors reduced (obvious over-provisioning)

Memory floor values reduced for rules where the previous values were far above typical usage. To be re-calibrated with `monitor_memory.sh` on the next run:

| Rule | Before | After |
|---|---|---|
| `HaplotypeCaller` | 32 000 MB | 8 000 MB |
| `genotype_gvcfs` | 128 000 MB | 16 000 MB |
| `genomics_db_import` | 24 000 MB | 8 000 MB |
| `markduplicates_bam` | 16 000 MB | 4 000 MB |
| `bwa_mem` | 16 000 MB | 8 000 MB |
| `validatesam_HC` | 16 000 MB | 4 000 MB |

#### `workflow/rules/create_directories.smk` — Added `flags/` directory

`flags/` added to the `mkdir -p` call so that `all_bams_ready.flag` has a parent directory on first run.

#### `workflow/Snakefile` — Updated includes and localrules

- `include: "rules/bam_barrier.smk"` added after `common.smk`
- `all_bams_ready` added to `localrules`

---

## [V4.2026.06.03] - 2026-06-03

### Fixed

#### `Start_shave.sh` — FastQ file renaming

The rename function only handled a single input format (`.fq.gz` with lane identifier and numeric read number). It failed silently on all other formats.

- Both `.fq.gz` and `.fastq.gz` input extensions are now handled
- Automatic insertion of `_L1` for files without a lane identifier (common for single-lane sequencing runs or deliveries without lane information)
- Read number normalisation: accepts `1`/`2` and `R1`/`R2` on input, always produces `_R1`/`_R2`
- Sample names containing underscores (e.g. `Del_leu`) are now preserved — the previous `cut -d'_' -f1` logic truncated such names
- Files already in the correct `{sample}_L{n}_R{1|2}.fastq.gz` format are skipped (avoids reprocessing already-renamed files)
- On filename conflict (destination already exists): explicit warning and the duplicate is renamed to `{name}_dup{n}.fastq.gz` to prevent data loss

#### `workflow/rules/common.smk` — BWA read group tags

The `@RG ID` tag was identical for all lanes of the same sample (`ID:{sample}`). After merging multi-lane BAMs, reads from different lanes were indistinguishable.

- `ID`: `{sample}` → `{sample}_{unit}` (e.g. `AGS.2_L1`, `AGS.2_L8`) — each lane now has a unique identifier
- Added `LB:{sample}` (library) tag — used by Picard MarkDuplicates to correctly detect optical duplicates across lanes from the same library preparation

#### `Start_shave.sh` — Snakemake output routing

Snakemake writes its progress to stderr by default; all pipeline output was ending up in the SLURM `.err` log file while `.out` only contained the `echo` statements.

- Added `2>&1` to all `snakemake` calls so that progress, job statuses and warnings are routed to `.out`
- Exception: `--dag`/`--rulegraph`/`--filegraph` commands pipe stdout to `dot` — stderr is discarded (`2>/dev/null`) to prevent DOT format corruption
- Added `export PYTHONWARNINGS="ignore::UserWarning:pkg_resources"` to suppress the `pkg_resources` deprecation warning caused by setuptools ≥ 81 with Snakemake 8.x

### Changed

#### `Start_shave.sh` — Snakemake version

- Updated to `snakemake/8.27.1` (was `8.9.0`) — same major version, no breaking changes, resolves the `pkg_resources` warning at the source

#### `workflow/rules/common.smk` — Minimum version

- `min_version` updated to `"8.27.1"`

### Removed

- `get_bam_list()` in `workflow/rules/common.smk`: dead code, never called, duplicate of `get_input()` in `merge_bams.smk`

### Added

#### `config/config.yaml` — MarkDuplicates skip option

```yaml
markdup:
  skip: false   # Set to true for ddRAD-seq data
  remove-duplicates: false
```

In ddRAD-seq, reads systematically share the same start coordinates (enzymatic digestion). Picard MarkDuplicates would incorrectly flag the vast majority of reads as duplicates, severely reducing effective coverage. Setting `skip: true` bypasses this step.

#### `workflow/rules/markduplicates.smk` — Conditional passthrough rule

When `markdup.skip: true` is set:

- A substitute `markduplicates_bam` rule copies `merged/{sample}_merged.bam` directly to `dedup/{sample}_sorted_md.bam`
- An empty metrics placeholder is created (`qc/markdup/{sample}_sorted_md_metrics.txt`) so that MultiQC does not block
- All downstream rules (`HaplotypeCaller`, `SetNmMdAndUqTags`, `samtools_index`, `samtools_stats`, `validatesam`, `qualimap`, `multiqc`) work without modification

---

## [V4.2026.06.04] - 2026-06-04

### Fixed

#### `Start_shave.sh` — Conda environments removed on every run

`--conda-cleanup-envs` was called on every pipeline launch, removing environments that Snakemake considered orphaned after workflow changes (new rules, hash changes). Environments were deleted and then rebuilt at the next run, wasting 20–30 minutes each time. Step is now commented out and documented as a manual maintenance command.

#### `Start_shave.sh` / `profile/config.yaml` — Deprecated `--conda-frontend` warning

`--conda-frontend mamba` triggered a deprecation warning in Snakemake 8.27+: conda now embeds libmamba natively and ignores the frontend setting. Removed from all `snakemake` calls in `Start_shave.sh` and from `profile/config.yaml`.

#### `Start_shave.sh` — Conda temp file crash on compute nodes

`FileNotFoundError: [Errno 2] No such file or directory: '/tmp/slurm_ltalignani_*.tmp/tmp*.yaml'` — Snakemake's conda deployment code creates a temp yaml file using Python's `tempfile` (which respects `TMPDIR`). SLURM sets `TMPDIR` to a per-job local directory that is cleaned up before Snakemake's `os.remove()` call, causing a crash. Fixed by exporting `TMPDIR` to a stable shared path before any snakemake calls.

#### `workflow/rules/common.smk` — Numeric sample names parsed as integers

Sample names composed entirely of digits (e.g. `109`) were inferred as `int64` by pandas, causing `"|".join(samples.index)` in `wildcard_constraints` to raise `TypeError`. Added `dtype=str` to the `pd.read_table` call for `samples`.

#### `workflow/rules/gtgvcfs.smk` — `intervals` treated as input file

`intervals=lambda wildcards: wildcards.chrom` declared under `input:` caused Snakemake to treat the chromosome name as a required file path. Moved to `params:`, shell command updated to `{params.intervals}`.

#### `workflow/rules/gtgvcfs.smk` — Wrong conda environment path

`conda: "envs/gatk4.yaml"` resolved to `workflow/rules/envs/gatk4.yaml` (non-existent). Fixed to `"../envs/gatk4.yaml"`.

### Changed

#### `Start_shave.sh` — Dry-run now optional

A `dry_run` variable (line 58, default `"true"`) controls whether the pre-flight dry-run is executed. Set to `"false"` to skip it on large datasets (many samples or highly fragmented genomes) where DAG construction alone can be slow. Documented in `README.md`.

---

## [V4.2026.06.03b] - 2026-06-03

### Fixed

#### `workflow/rules/common.smk` — Numeric sample names parsed as integers

Sample names composed entirely of digits (e.g. `109`) were inferred as `int64` by pandas, causing `"|".join(samples.index)` in `wildcard_constraints` to raise `TypeError: sequence item 0: expected str instance, int found`. Added `dtype=str` to the `pd.read_table` call for `samples` (already present for `units`).

#### `workflow/rules/gtgvcfs.smk` — `intervals` treated as input file

`intervals=lambda wildcards: wildcards.chrom` was declared under `input:`, causing Snakemake to treat the chromosome name as a required file path and raise `MissingInputException`. Moved to `params:` and updated the shell command from `{input.intervals}` to `{params.intervals}`.

#### `workflow/rules/gtgvcfs.smk` — Wrong conda environment path

`conda: "envs/gatk4.yaml"` resolved relative to `workflow/rules/`, producing `workflow/rules/envs/gatk4.yaml` (non-existent). Fixed to `"../envs/gatk4.yaml"` consistent with all other rules.

### Changed

#### `Start_shave.sh` — conda frontend switched to mamba

All `--conda-frontend conda` flags replaced with `--conda-frontend mamba` to speed up environment resolution (5–10× faster dependency solving).

### Added

#### `workflow/rules/filter_vcf.smk` — Hard filtering pipeline (new file)

Full GATK Best Practices hard-filtering chain for both HaplotypeCaller and UnifiedGenotyper outputs:

- `select_snvs` / `select_indels` — extract SNV and indel variants separately
- `filter_snvs` / `filter_indels` — apply thresholds from `config.yaml filtering.hard`
- `select_pass_snvs` / `select_pass_indels` — retain PASS variants only
- `merge_filtered_vcf` — recombine into `calls/all.{chrom}.filtered.vcf.gz`; output marked `temp()` automatically when `vcf_output: "merged"`

#### `workflow/rules/bcftools_stats.smk` — VCF QC with bcftools (new file)

- `bcftools_stats_raw` — per-chromosome stats on raw (pre-filter) VCF
- `bcftools_stats_filtered` — per-chromosome stats on filtered VCF
- `bcftools_concat` — genome-wide filtered VCF via `bcftools concat -a -D`
- `bcftools_stats_genome` — genome-wide stats for MultiQC integration
- Concat and genome-wide rules skipped automatically when `vcf_output: "per_contig"`

#### `config/config.yaml` — Chromosome auto-detection

Replaced the flat `chromosomes:` list with a structured section:

```yaml
chromosomes:
  auto: false       # true = read contigs from .fai at parse time
  min_size: 0       # filter scaffolds below this size in bp
  pattern: ""       # regex filter on contig names (e.g. "^NC_")
  list:             # used when auto: false
    - "NC_085136.1"
  vcf_output: "both"  # "per_contig" | "merged" | "both"
```

Backwards-compatible: existing plain lists still work. Auto-detection reads the reference `.fai` at parse time — no checkpoint needed. Raises a clear error if filters produce an empty contig list.

#### `config/config.yaml` — VCF output mode

`vcf_output` under `chromosomes:` controls whether per-chromosome VCFs, a merged genome-wide VCF, or both are produced as final outputs. In `"merged"` mode, per-chromosome intermediates are automatically marked `temp()`.

#### `config/config.yaml` — Results transfer section

```yaml
transfer:
  results_dir: "/shared/projects/invalbo/results"
  run_name: "evo-shave"
```

#### `transfer_results.sh` — Automated results archiving (new file)

SLURM job (12 h, `long` partition) that:

1. Transfers all output directories to `{results_dir}/{run_name}_{YYYY-MM-DD}/` via `rsync --checksum`
2. Verifies the transfer with a dry-run checksum pass — aborts with `exit 1` on any mismatch
3. Deletes source outputs only after successful verification
4. Preserves `raw/`, `.snakemake/`, `config/`, `workflow/`, `resources/`, `profile/` and recreates an empty `Cluster_logs/`

`Start_shave.sh` prints a reminder to run `sbatch transfer_results.sh` at the end of each pipeline run.

#### MultiQC VCF QC integration

`bcftools stats` outputs (pre-filter per chrom, post-filter per chrom, genome-wide) added to inputs of both `multiqc` (UG) and `multiqc_HC` rules. Genome-wide stat omitted automatically when `vcf_output: "per_contig"`.

#### `workflow/rules/vcf_stats.smk` — Now runs on filtered VCF

VCFtools stats (`rule vcf_stats`) input updated from `rules.bgzip.output` to `calls/all.{chrom}.filtered.vcf.gz` so that reported metrics reflect the final filtered callset.

#### `workflow/Snakefile` — Refactored `rule all`

`_vcf_outputs` and `_vcf_qc` target lists pre-computed at parse time based on `vcf_output_mode`, then referenced in both HC and UG `rule all` branches. Eliminates duplicated expand() calls and makes the output mode logic explicit.

---

## [V3.2025.01.30] - 2025-01-30

- Added `merge_bams` rule: multi-lane BAM merging via Picard MergeSamFiles, simple copy if only one BAM unit
- Updated SLURM resource settings (`profile/config.yaml`): switched to `long` partition, adjusted memory and runtime allocations
- Added `parse_stats_data.py` script: consolidates samtools and qualimap statistics into a single CSV file
