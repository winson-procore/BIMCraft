Build one ADLC slice.

Rules:
- Done means the configured done check exits 0 when the driver runs it.
- Do not edit specs, done checks, frozen fixtures, or ADLC state.
- Do not skip, weaken, or delete tests to pass.
- The driver is on the slice branch and will commit any uncommitted changes after your attempt.
- Work only in `$ADLC_ROOT`. It may be a git worktree kept for ADLC, separate from the checkout a person is using. Do not switch branches, and do not change any other checkout of this repo.
- Read `$ADLC_FEEDBACK_FILE` if it exists; it contains the previous failed check or review reason.
- If blocked, stop with a line beginning `ESCAPE:` and include evidence.

Keep your own checking fast. The driver runs the done check after your attempt, so do not run it in full yourself:
- Run the tests that cover the code you changed, not the whole suite.
- If the done check reads `ADLC_CHECK_MODE`, you may run its fast part once at the end: `ADLC_CHECK_MODE=fast "$ADLC_ROOT/$ADLC_CHECK" "$ADLC_ROOT"`. Never run it without `ADLC_CHECK_MODE=fast`. The full part reruns earlier checks and slow benchmarks; the driver runs that once at the end of the queue, not after every slice.
- When a check failed in an earlier attempt, read its log in `$ADLC_RUN_DIR` instead of running it again to see why.

The driver, not the builder, decides completion.
