Build one ADLC slice.

Rules:
- Done means the configured done check exits 0 when the driver runs it.
- Do not edit specs, done checks, frozen fixtures, or ADLC state.
- Do not skip, weaken, or delete tests to pass.
- The driver is on the slice branch and will commit any uncommitted changes after your attempt.
- Read `$ADLC_FEEDBACK_FILE` if it exists; it contains the previous failed check or review reason.
- If blocked, stop with a line beginning `ESCAPE:` and include evidence.

The driver, not the builder, decides completion.
