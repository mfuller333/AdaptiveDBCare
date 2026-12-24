---
name: review-statistics-maintenance
description: Diagnose AdaptiveDBCare statistics selection, Change Tracking, logging and availability group handling. Use for statistics issues or changes to the SQL integration tests.
---

# Review a statistics update

Reproduce the reported header version and SQL build in an isolated database. Capture the sanitized parameters, target role and log location.

1. Start with `@WhatIf = 1` and filter `DBA.UpdateStatsLog` in the installation database by the printed run ID. Distinguish a skipped preview from an attempted update by checking action, status and error details.
2. Compare the modification counter with rows at the previous statistics update. Check zero rows with changes, an absent baseline, exactly the threshold, no changes and ALL_CHANGES. Inspect internal types 209 and 210 separately. Expect one command per qualifying internal table with stats ID 0 and name ALL.
3. Check target and log access before discovery and execution. Standalone databases remain eligible. An AG member needs a confirmed local primary. Verify queued skips after a role change and successful work on the next database.
4. On a disposable instance run both scripts in `tests/` with `-ServerInstance`. They create and drop databases. Report the observed log rows, errors and cleanup. Keep live failover and actual job identity validation separate from simulated inputs.
