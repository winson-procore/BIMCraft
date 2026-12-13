Review the pull request after the ADLC driver has created or updated it.

Inputs:
- Pull request URL or number: `$ADLC_PR`
- Slice context: `$ADLC_CONTEXT_FILE`
- Done check: `$ADLC_CHECK`
- Latest run folder: `$ADLC_RUN_DIR`

Rules:
- Do not post to GitHub.
- Do not edit files.
- Read the pull request body, diff and checks.
- Do not run the done check or the whole test suite; the driver runs the check and keeps its logs in `$ADLC_RUN_DIR`.
- Treat failed checks as issues.
- Look for the same issues a final human PR review would catch: wrong behavior, weakened tests/checks, missing acceptance criteria, fragile shortcuts, security/privacy risk, or unclear code.
- If you find any issue that should be fixed before merge, explain it and end with `VERDICT: BLOCK <reason>`.
- If the PR is ready to merge, end with exactly `VERDICT: PASS`.
