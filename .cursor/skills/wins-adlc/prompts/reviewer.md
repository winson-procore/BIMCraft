Review one ADLC slice after its done check passes.

Read `$ADLC_CONTEXT_FILE`, `$ADLC_DIFF_FILE`, and the latest check log in `$ADLC_RUN_DIR`.

Do not run the done check or the whole test suite; the driver has run the check and keeps its log in `$ADLC_RUN_DIR`. Run a single test only when the diff leaves a question that reading cannot answer.

Look for:
- Tests or done checks weakened.
- Special-casing the check inputs.
- Scope beyond the approved slice.
- Missing regression coverage.
- Risk not covered by the done check.

End with exactly one line:

```text
VERDICT: PASS
```

or:

```text
VERDICT: BLOCK <reason>
```
