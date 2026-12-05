def get_mem_mb(wildcards, attempt):
    if isinstance(attempt, int) and attempt > 0:
        return attempt * 16000
    else:
        raise ValueError("Attempt must be a positive integer")


reference_file = config["refs"]["reference"]
dictionary = config["refs"]["dict"]

###############################################################################
# Aligner selection (config: aligner)
#
# All three aligners share the same bwa-mem CLI for this pipeline
# (-M -T 0 -t -R) and write SAM to stdout, so only the binary, the conda
# env and the required index files differ. The index formats are NOT
# interchangeable — build the index for the chosen aligner next to the
# reference FASTA before running the pipeline:
#   bwa-mem  : bwa index <ref>       -> .amb .ann .bwt .pac .sa
#   bwa-mem2 : bwa-mem2 index <ref>  -> .amb .ann .bwt.2bit.64 .pac .0123
#   bwa-mem3 : bwa-mem3 index <ref>  -> .amb .ann .bwt.2bit.64 .pac
#             (a bwa-mem2 index works as-is for bwa-mem3)
# If bwa-mem2/bwa-mem3 reports "ERROR: prefix is too long!", invoke it by
# absolute path (e.g. $(command -v bwa-mem2) index <ref>): its launcher is
# broken for bare-name invocations when PATH exceeds ~4087 chars.
###############################################################################
ALIGNERS = {
    "bwa-mem": {
        "binary": "bwa",
        "env": "../envs/bwa-0.7.17.yaml",
        "idx_exts": (".amb", ".ann", ".bwt", ".pac", ".sa"),
    },
    "bwa-mem2": {
        "binary": "bwa-mem2",
        "env": "../envs/bwa-mem2.yaml",
        "idx_exts": (".amb", ".ann", ".bwt.2bit.64", ".pac", ".0123"),
    },
    "bwa-mem3": {
        "binary": "bwa-mem3",
        "env": "../envs/bwa-mem3.yaml",
        "idx_exts": (".amb", ".ann", ".bwt.2bit.64", ".pac"),
    },
}

aligner = str(config.get("aligner", "bwa-mem")).strip()
if aligner not in ALIGNERS:
    raise ValueError(
        f"config 'aligner' = '{aligner}' is not supported — "
        f"use one of: {', '.join(ALIGNERS)}"
    )
_aligner = ALIGNERS[aligner]


rule bwa_mem:
    message:
        "Mapping with {params.binary} for {wildcards.sample} sample of the unit {wildcards.unit}"
    priority: 85
    resources:
        partition="fast",
        cpus_per_task=16,
        mem_mb=lambda wildcards, attempt: get_mem_mb(wildcards, attempt),
        java_mem_overhead_mb=4000,  # reserved for bwa mem's own footprint + JVM off-heap; both run concurrently in the same cgroup allocation
        runtime=360,
    input:
        reads=[
            "trimmed/{sample}_{unit}_trimmomatic_R1.fastq.gz",
            "trimmed/{sample}_{unit}_trimmomatic_R2.fastq.gz",
        ],
        ref=reference_file,
        idx=multiext(reference_file, *_aligner["idx_exts"]),
    output:
        "mapped/{sample}_{unit}_sorted.bam",
    log:
        "logs/bwa_mem/{sample}_{unit}_sorted.log",
    params:
        binary=_aligner["binary"],
        extra=lambda wildcards: get_read_group(wildcards),  #r"-R '@RG\tID:{sample}\tSM:{sample}\tCN:SC\tPL:{platform}'",
        msp="-M",  # Mark Shorter Splits for Picard compatibility
        out_al="-T 0",
        sort_order="coordinate",  # Can be 'queryname' or 'coordinate'.
        sort_extra="--CREATE_INDEX TRUE",  # Extra args for samtools/picard.
    threads: 16
    conda:
        _aligner["env"]
    shell:
        """
        # Invoke the aligner by absolute path: the bwa-mem2/bwa-mem3 runsimd
        # launcher fails with "ERROR: prefix is too long!" when invoked by bare
        # name with a PATH longer than ~4087 chars (its Intel safe_str_lib
        # strncpy_s rejects destsz >= 4097; upstream bwa-mem2 issue #224).
        # command -v resolves to $CONDA_PREFIX/bin/<binary> in the active env.
        ($(command -v {params.binary}) mem {params.msp} {params.out_al} -t {resources.cpus_per_task} {params.extra} \
            {input.ref} \
            {input.reads} | picard SortSam -Xmx$(( {resources.mem_mb} - {resources.java_mem_overhead_mb} ))M \
            -Djava.io.tmpdir=tmp \
            --INPUT /dev/stdin \
            --TMP_DIR tmp \
            --SORT_ORDER {params.sort_order} {params.sort_extra} \
            --OUTPUT {output}) 2> {log}
        """


###############################################################################
# Reference preparation — built automatically when missing
#
# build_aligner_index and create_reference_dict produce the files that bwa_mem
# and the GATK rules declare as inputs. When the files already exist next to
# the reference (the normal case) Snakemake skips the rules; when they are
# missing (new reference, or aligner switch) the first run builds them before
# any alignment / GATK job. The rules are wildcard-free: there is a single
# reference, so there is a single job — no race even with hundreds of
# downstream jobs.
#
# The reference .fai is the one file the pipeline CANNOT build: it is read at
# parse time to auto-detect chromosomes, so it must exist before snakemake
# starts (samtools faidx <ref>). See common.smk::get_chromosomes.
###############################################################################

rule build_aligner_index:
    message:
        "Building the {params.binary} index for the reference (missing index files)"
    priority: 90
    input:
        reference_file
    output:
        multiext(reference_file, *_aligner["idx_exts"])
    conda:
        _aligner["env"]
    params:
        binary=_aligner["binary"],
    log:
        f"logs/bwa_index/{aligner}.log",
    resources:
        cpus_per_task=1,
        mem_mb=32000,
        runtime=180,
    shell:
        """
        # Indexing is single-threaded for all three aligners.
        # Absolute path: the bwa-mem2/bwa-mem3 runsimd launcher fails with
        # "ERROR: prefix is too long!" when invoked by bare name with a PATH
        # longer than ~4087 chars (Intel safe_str_lib, upstream bwa-mem2#224).
        ($(command -v {params.binary}) index {input}) 2> {log}
        """


rule create_reference_dict:
    message:
        "Building the GATK sequence dictionary for the reference (missing .dict)"
    priority: 90
    input:
        reference_file
    output:
        dictionary
    conda:
        "../envs/picard-3.2.yaml"
    log:
        "logs/bwa_index/dictionary.log",
    resources:
        cpus_per_task=1,
        mem_mb=8000,
        runtime=30,
    shell:
        """
        # Short forms -R/-O: accepted by both pinned picard versions
        # (linux-64 pin = 3.3.0, old KEY=value syntax removed; osx-64 pin = 3.2.0).
        picard CreateSequenceDictionary \
            -R {input} \
            -O {output} 2> {log}
        """
