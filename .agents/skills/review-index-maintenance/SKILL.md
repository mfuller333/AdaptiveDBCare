---
name: review-index-maintenance
description: Review AdaptiveDBCare index rebuild candidates, partition selection, workload gates and generated ALTER INDEX commands. Use for rebuild issues and regression tests.
---

# Review an index candidate

Start with the header version, engine build, edition and a sanitized invocation. Compare the installed script with the reported revision before using current defaults.

1. Reproduce in a disposable user database with a writable log. Preview with a single explicit target and `@WhatIf = 1`. This scans metadata and writes log rows. Set `@MinAvgFragmentSizePages = NULL` to isolate density, then repeat with the original threshold.
2. Compare the same leaf partition in `DBA.IndexBloatRebuildLog`. Record page count, source fill factor, density, average fragment size, fragmentation, guard and candidate reason. Low fill factor slack reduces the density threshold. Usage evidence is index-wide and can reset.
3. Review the logged command against edition, partitioning and compression. Check lock waits and the offline retry separately. A runtime limit only controls starting new work.
4. Run `./tests/Test-MaintenanceRoles.ps1 -ServerInstance <disposable-instance>`. For performance claims compare the same plan, parameters, reads, CPU and duration. Report simulated roles separately from live failover tests.
