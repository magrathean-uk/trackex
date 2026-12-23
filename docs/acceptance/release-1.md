build: 18
commit: ea4ffe68e52923976d090fc823bde7e17079ea5d

# Release 1 acceptance

**Closed on 19 December 2026.** The owner accepted release 1 on that day. What follows is the record as it stood on 1 December, not a list of open work.

Baseline recorded 1 December 2026 at 17:56 GMT. The build and commit above identify the latest recorded private installation on 28 November. The next device candidate will get its own build number and receipt after the synthetic migration and restore rehearsals. The [build-10 report](release-1-build-10.md) is dated evidence for that earlier candidate.

| Evidence | Baseline |
|---|---|
| Reviewed engineering base | `552623aaa8181b11865fe0cd6da7533a6b85c00c` contains the reviewed demo merge. Its demo review reported 0 high, 0 medium and 5 low findings, and nine selected app tests passed. |
| Remote main | `aac79e15e0aa5577073ce5d25595d2b7ad98f849` in both the local tracking ref and GitHub's commits API. The engineering base was 12 commits ahead. |
| Published tag | Local `v1.0.0` peels to `aac79e15e0aa5577073ce5d25595d2b7ad98f849`. The [private GitHub release](https://github.com/magrathean-uk/trackex/releases/tag/v1.0.0) has zero uploaded assets. |
| Published hub and compatibility | [PyPI 1.0.0](https://pypi.org/project/trackex-hub/1.0.0/) is the only published version, with three wheels and one source distribution. The release tag and the engineering base have identical hub trees, with migrations through schema 10 and the existing v1 API. The 28 November deployment receipt observed schema 10 and passing health and readiness checks. An end-to-end run from a new mobile candidate against 1.0.0 remains open. |
| UK App Store | [Bundle lookup](https://itunes.apple.com/lookup?bundleId=com.magrathean.trackex&country=gb) returned zero results. Private App Store Connect state was outside this read. |
| Baseline checks | Lint passed. The full Swift run failed in the mocked zone backup interleaving and its focused retry passed. The full Rust run and focused retry failed in the snapshot group-ownership assertion on the external Mac volume. See the December review for the exact commands and outputs. |

| Open acceptance | Evidence needed |
|---|---|
| Point migration and rollback | Synthetic legacy data retains existing rows and references, acknowledges two same-time Watch fixes independently and delivers both once to a test hub. A copy-based restore and forward replay preserve later input. |
| Deletion restore and zone safety | A synthetic pre-delete backup cannot expose deleted data to fresh or existing clients. Later visits survive. Verify visible history, cached and offline history, both map modes and the unreadable zone-backup case. |
| Device behaviour | A signed candidate on the iPhone and Watch, with locked-phone handover and automatic return, stop-alert observation, excluded-zone and Health import checks, and a written owner verdict. Build 18 has an installation receipt and no signed verdict. |
| Public release | Prepared pages, compatible hub, matching screenshots and a passing candidate gate, followed by an approved submission and UK listing verification. |

Private receipts are indexed in the Trackex December project packet. Device acceptance uses [the acceptance protocol](protocol.md).
