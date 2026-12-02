# Smoke test evidence for aivars/shipcrew#1

Real-Simulator smoke test of `verify-ios.sh` at PR commit `f794f04`.
Xcode 27.2, iOS 27.2 runtime (24B8117), iPhone 17 Pro simulator. 35 of 35 checks passed.

- `smoke-run.sh`: the test (build, shoot, rebuild, replay, plus the review points).
- `app/`: the throwaway SwiftUI app it runs against, with `verify-ios.sh` copied to
  `.claude/skills/verify-smoke/scripts/verify.sh` and its config block and `seed_app` filled in.
  On each launch the app writes its build marker, a launch counter, the seed file and its
  arguments to `Documents/last-run.txt`.
- `smoke.log`: the full output of the run (local paths replaced).
- `manifest.tsv`: the evidence manifest the script wrote.
- `screenshots/`: six of the shots, one per claim in the PR comment.

To reproduce: `bash smoke/smoke-run.sh <copy of app/ in its own git repo>`. The script runs the app
from a git repo because the build stamp needs one, and `tmp/` must be git-ignored.
