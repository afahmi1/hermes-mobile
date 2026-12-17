# shellcheck shell=bash
# Manual signing after the signed IPA passed its check: upload, then the record. Without an API key nothing here
# can watch processing, add the build to a tester group or set What to Test, so the summary says where to look.

# manual_publish ARCHIVE REF: upload, record the ship, tag build-N and push the tag, keep the archive for Xcode.
manual_publish() {
  local archive=$1 ref=$2
  say "9. Upload (TestFlight only: no App Review, no store version)"
  ipa_upload "$archive" || return 1
  if [ "$DRY_RUN" != 1 ]; then
    grep -h 'Upload succeeded' "$WORK_DIR/logs/upload.log" 2>/dev/null | tail -n 1 | sed 's/^.*: \(Upload succeeded\)/  \1/' || true
  fi
  say "10. Record"
  say "  state: $HMTF_STATE gets $PROFILE = $VERSION ($BUILD) from $ref"
  if [ "$DRY_RUN" != 1 ]; then
    state_record "$PROFILE" "$ref" "$SHA" "$BUILD" "$VERSION" || warn "could not write $HMTF_STATE"
  fi
  tag_build
  keep_archive "$archive"
}

# tag_build: the annotated tag build-N on the shipped commit, pushed so the build-number scan on every Mac and
# branch sees it. An existing tag is left alone.
tag_build() {
  local at
  if at=$(git -C "$REPO" rev-parse -q --verify "refs/tags/build-$BUILD^{commit}" 2>/dev/null); then
    say "  tag build-$BUILD exists already (at ${at:0:10}): not tagged, not pushed"
    return 0
  fi
  if ! run git -C "$REPO" tag -a "build-$BUILD" -m "TestFlight build $BUILD ($VERSION), uploaded from this Mac" "${SHA:-<sha>}"; then
    warn "could not tag build-$BUILD"; return 0
  fi
  run git -C "$REPO" push --quiet origin "refs/tags/build-$BUILD" ||
    warn "could not push the tag; push it by hand: git -C $REPO push origin build-$BUILD"
}

# keep_archive ARCHIVE: moves it into Xcode's archives folder, so its symbols outlive the scratch folder and it
# shows in Xcode's Organizer. Sets KEPT_ARCHIVE.
keep_archive() {
  local dir dest
  dir=$HMTF_ARCHIVES/$(date +%Y-%m-%d); dest=$dir/$(basename "$1"); KEPT_ARCHIVE=$1
  if [ "$DRY_RUN" != 1 ] && [ -e "$dest" ]; then warn "$dest exists; the archive stays in $1"; return 0; fi
  run mkdir -p "$dir" || { warn "could not make $dir; the archive stays in $1"; return 0; }
  if run mv "$1" "$dest"; then KEPT_ARCHIVE=$dest; else warn "could not move the archive; it stays in $1"; fi
}

# manual_summary REF SHA SUBJECT: what happened, and what only a person (or an API key) can see or do next.
manual_summary() {
  say ""
  say "Uploaded: Prometheus $VERSION ($BUILD), profile $PROFILE ($P_BUNDLE_ID), manual signing"
  say "From:     $1 at ${2:0:10}: $3"
  say "Archive:  $KEPT_ARCHIVE (Xcode > Window > Organizer lists it)"
  say "Not done: without an API key this cannot watch processing, add the build to a tester group or set What to Test."
  say "Look:     the TestFlight app on the phone, or App Store Connect > Apps > Prometheus > TestFlight."
  say "          Processing takes 5 to 30 minutes. A group without automatic access needs the build added there by hand."
  say "Notes:    What to Test, if you want to paste it in App Store Connect:"
  printf '%s\n' "${NOTES:-}" | sed 's/^/    /'
  say "Next:     a PR that sets CURRENT_PROJECT_VERSION = $BUILD in Base.xcconfig"
}
