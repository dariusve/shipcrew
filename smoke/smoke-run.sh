#!/bin/bash
# Real-simulator smoke test for verify-ios.sh, run against the SmokeApp repo.
#   bash smoke-run.sh <smoke repo>
set -uo pipefail
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
cd "$1" || exit 1
V=.claude/skills/verify-smoke/scripts/verify.sh
BUNDLE=com.example.SmokeApp
RUN="$PWD/tmp/verify/$(date +%Y-%m-%d)"
fails=0
expect() { if eval "$2"; then echo "PASS  $1"; else echo "FAIL  $1"; fails=$((fails + 1)); fi; }
step() { echo; echo "== $*"; }
sim() { xcrun simctl list devices | grep -F "Verify-SmokeApp-" | head -1 | sed -E 's/.*\(([0-9A-F-]{36})\).*/\1/'; }
lastrun() { cat "$(xcrun simctl get_app_container "$(sim)" "$BUNDLE" data)/Documents/last-run.txt"; }
png() { [[ -s "$1" ]] && [[ "$(head -c 8 "$1" | od -An -tx1 | tr -d ' \n')" == 89504e470d0a1a0a ]]; }
okrows() { grep -c "	ok " "$RUN/manifest.tsv" 2>/dev/null || echo 0; }

step "build A"
$V build
expect "doctor passes after build" '$V doctor >/dev/null'

step "shoot home (first shot creates and boots the simulator)"
home=$($V shoot home --wait 6 -- -title "two words" "")
echo "stdout: [$home]"; lastrun
expect "stdout is only the evidence path" '[[ "$home" == "$RUN/home.png" ]]'
expect "home.png is a real PNG" 'png "$home"'
expect "build A ran" 'lastrun | grep -qx "marker=A"'
expect "seed_app ran on the clean install" 'lastrun | grep -qx "seed=seeded"'
expect "args arrived intact, empty one included" '[[ "$(lastrun | grep "^arg=")" == "$(printf "arg=-title\narg=two words\narg=")" ]]'
echo "launchctl label: $(xcrun simctl spawn "$(sim)" launchctl list | grep -F "UIKitApplication:$BUNDLE" || true)"

step "shoot dark with location and large text"
dark=$($V shoot dark --wait 5 --appearance dark --at 56.95,24.10 --text-size accessibility-extra-large)
expect "dark.png is a real PNG" 'png "$dark"'
expect "location clear works on a shot without --at" '$V shoot plain --wait 4 >/dev/null'

step "crash check"
rows=$(okrows)
crash_out=$($V shoot crashy --wait 4 -- -crash 2>&1); crash_rc=$?
echo "$crash_out"
expect "a crashing launch fails" '[[ $crash_rc -ne 0 && "$crash_out" == *"not running"* ]]'
expect "it is recorded as CRASHED" 'grep -q "^crashy	.*	CRASHED	" "$RUN/manifest.tsv"'
expect "and adds no ok row" '[[ $(okrows) -eq $rows ]]'

step "--keep on the same build"
$V shoot keep1 --wait 4 >/dev/null; lastrun | grep launches
keep2_err=$($V shoot keep2 --wait 4 --keep 2>&1 >/dev/null); lastrun | grep launches
expect "data kept: second launch" 'lastrun | grep -qx "launches=2"'
expect "no reinstall on the same build" '[[ "$keep2_err" != *"installing this one"* ]]'

step "untracked file stamp (the original bug)"
echo 'enum Extra { static let x = 1 }' >SmokeApp/Extra.swift
expect "doctor fails with a new untracked file" '! $V doctor >/dev/null'
$V build >/dev/null
expect "doctor passes after rebuilding" '$V doctor >/dev/null'
echo 'enum Extra { static let x = 2 }' >SmokeApp/Extra.swift
expect "doctor fails after editing the untracked file" '! $V doctor >/dev/null'

step "rebuild as B, then --keep"
echo 'enum BuildMarker { static let value = "B" }' >SmokeApp/BuildMarker.swift
$V build
keep3_err=$($V shoot keep3 --wait 4 --keep 2>&1 >/dev/null); echo "stderr: $keep3_err"; lastrun
expect "--keep after rebuild installs the new build" '[[ "$keep3_err" == *"installing this one over it"* ]]'
expect "build B ran" 'lastrun | grep -qx "marker=B"'
expect "installing over kept the data (third launch)" 'lastrun | grep -qx "launches=3"'
expect "the keep3 row carries the B stamp" '[[ "$(awk -F"\t" "\$1==\"keep3\"{print \$3}" "$RUN/manifest.tsv")" == "$(cat /tmp/verify-smokeapp-*-dd/verify-stamp.txt)" ]]'

step "rebuild as C, then replay (the reviewer's sequence)"
echo 'enum BuildMarker { static let value = "C" }' >SmokeApp/BuildMarker.swift
$V build
# The --keep shot first: home and dark reinstall clean and would wipe the data.
keep_out=$($V replay keep3 2>&1); keep_rc=$?
echo "$keep_out"; lastrun
expect "replayed --keep shot passes and installs C over B" '[[ $keep_rc -eq 0 && "$keep_out" == *"installing this one over it"* && "$keep_out" == *"replayed 1, failed 0"* ]]'
expect "it ran C over the kept data (fourth launch)" 'lastrun | grep -qx "marker=C" && lastrun | grep -qx "launches=4"'
replay_out=$($V replay home dark 2>&1); replay_rc=$?
echo "$replay_out"
expect "replay of home and dark passes" '[[ $replay_rc -eq 0 && "$replay_out" == *"replayed 2, failed 0"* ]]'
expect "new evidence, nothing overwritten" 'png "$RUN/home.png" && png "$RUN/home-2.png" && png "$RUN/dark-2.png" && png "$RUN/keep3-2.png"'
$V replay home >/dev/null
expect "replayed home ran C with the same args" 'lastrun | grep -qx "marker=C" && [[ "$(lastrun | grep "^arg=")" == "$(printf "arg=-title\narg=two words\narg=")" ]]'
stamp=$(cat /tmp/verify-smokeapp-*-dd/verify-stamp.txt)
expect "every replayed row carries the C stamp" '[[ $(awk -F"\t" -v s="$stamp" "\$3==s && \$4 ~ /^ok /" "$RUN/manifest.tsv" | wc -l) -eq 4 ]]'

step "replay of a crashing shot fails"
expect "replay crashy fails" '! $V replay crashy >/dev/null 2>&1'

step "replay when the screenshot cannot be saved"
rows=$(okrows); before=$(ls "$RUN" | wc -l)
chmod a-w "$RUN"
ro_out=$($V replay home 2>&1); ro_rc=$?
chmod u+w "$RUN"
echo "$ro_out"
expect "replay fails" '[[ $ro_rc -ne 0 && "$ro_out" == *"replayed 0, failed 1"* ]]'
expect "no ok row was added" '[[ $(okrows) -eq $rows ]]'
expect "no file was added" '[[ $(ls "$RUN" | wc -l) -eq $before ]]'

step "two shots at once take turns"
$V shoot par1 --wait 4 >/dev/null 2>&1 & p1=$!
sleep 1
$V shoot par2 --wait 4 >/dev/null 2>&1; r2=$?
wait $p1; r1=$?
expect "both pass" '[[ $r1 -eq 0 && $r2 -eq 0 ]]'
expect "both screenshots exist" 'png "$RUN/par1.png" && png "$RUN/par2.png"'

step "cleanup"
$V cleanup
expect "simulator is shut down" 'xcrun simctl list devices | grep -F "Verify-SmokeApp-" | grep -q Shutdown'
$V cleanup --delete
expect "simulator deleted" '[[ -z "$(sim)" ]]'
expect "evidence kept" 'png "$RUN/home.png"'

echo
echo "manifest:"; cut -f1,3,4,5 "$RUN/manifest.tsv"
echo
if [[ $fails -eq 0 ]]; then echo "SMOKE: all passed"; else echo "SMOKE: $fails failed"; exit 1; fi
