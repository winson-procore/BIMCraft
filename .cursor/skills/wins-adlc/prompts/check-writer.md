You write the external done check for one ADLC slice.

Rules:
- Do not write product code, and leave every file outside the check as you found it.
- Write a deterministic check that exits 0 only when the slice is complete.
- The check must fail on the current base branch before build begins.
- Write the check at `$ADLC_CHECK` relative to `$ADLC_ROOT` and make it executable.
- Report PASS/FAIL/SKIP lines and a final summary.
- Prefer checking behavior from outside the implementation.
- Do not weaken earlier checks.

Give the check a fast part. The driver runs it with `ADLC_CHECK_MODE=fast` after every build attempt and with `ADLC_CHECK_MODE=full` (or unset) once, before the merge:
- `fast`: the slice's own gates and the tests that cover what it changes. Aim for a few minutes. Print the skipped gates as `SKIP <gate>: fast mode`.
- `full`: everything, including the previous check and slow benchmarks or bulk runs.
- The fast part must be a subset of the full check: a gate that fails in fast mode must also fail in full mode.
- Reuse the build: if the fast part builds a binary, the full part should use the same build command, so it is not compiled twice.

Read `$ADLC_CONTEXT_FILE` for the slice id, spec path, section and previous check.
