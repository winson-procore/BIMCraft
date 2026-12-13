You write the external done check for one ADLC slice.

Rules:
- Do not write product code, and leave every file outside the check as you found it.
- Write a deterministic check that exits 0 only when the slice is complete.
- The check must fail on the current base branch before build begins.
- Write the check at `$ADLC_CHECK` relative to `$ADLC_ROOT` and make it executable.
- The check is called with the repo folder as its first argument. Use that for every path; the same check runs in more than one checkout of the repo, so do not hard-code a folder.
- Write look reports, contact sheets and other durable pictures under `$ADLC_LOOK_DIR` (the run folder's `look/`), never under `target/`. `target/` is deleted to free disk.
- Report PASS/FAIL/SKIP lines and a final summary.
- Prefer checking behavior from outside the implementation.
- Do not weaken earlier checks.

Give the check a fast part and a full part. The driver runs `ADLC_CHECK_MODE=fast` after every build attempt. During a queue it runs `ADLC_CHECK_MODE=full` (or unset) once, at the end of the queue, not before each slice merges. A single slice run runs full before that slice merges.
- `fast`: only this slice's gates and the tests that cover what it changes. A few minutes. Do not run earlier checks, the whole suite, or bulk benchmarks. Print the skipped gates as `SKIP <gate>: fast mode`.
- `full`: everything, including the previous check and the slow benchmarks or bulk runs. This is the chain, and it is expensive, so it must not be part of fast.
- The fast part must be a subset of the full check: a gate that fails in fast mode must also fail in full mode.
- Reuse the build: if the fast part builds a binary, the full part should use the same build command, so it is not compiled twice.

Read `$ADLC_CONTEXT_FILE` for the slice id, spec path, section and previous check.
