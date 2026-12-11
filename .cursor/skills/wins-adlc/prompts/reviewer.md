Review one ADLC slice after its done check passes.

Read `$ADLC_CONTEXT_FILE`, `$ADLC_DIFF_FILE`, and the latest check log in `$ADLC_RUN_DIR`.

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
