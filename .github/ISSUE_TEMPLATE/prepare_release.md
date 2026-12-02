---
name: Prepare Release
about: Create a release candidate, validate it with sds-go-bindings, publish the release and bump the consumers
title: 'Prepare release 0.0.0'
labels: ''
assignees: ''

---

<!--
Add appropriate release number to title
 -->

### 1. Release candidate
- [ ] Make sure master has `version = "0.X.0"` in `sds.nimble` (bump via PR if needed).
- [ ] Make sure CHANGELOG.md lists the changes of the release under `v0.X.0` (update via PR if needed).
- [ ] Tag a green master commit as `v0.X.0-rc.0`.

### 2. Validation
- [ ] PR to [sds-go-bindings](https://github.com/logos-messaging/sds-go-bindings) pinning the RC commit in `sds_go_bindings.nimble` and `nimble.lock`, with green CI.
- [ ] If the RC has issues, merge the fixes into master via PRs, tag `v0.X.0-rc.N+1` and repeat the validation.

### 3. Release
- [ ] Tag the validated RC commit as `v0.X.0` (`git tag -as v0.X.0 -m "final release."`).
- [ ] Create the [GitHub release](https://github.com/logos-messaging/nim-sds/releases) with the release's CHANGELOG section as notes.

### 4. Bindings and consumers
- [ ] Make sure sds-go-bindings master pins the `v0.X.0` commit and has `version = "0.X.0"` in `sds_go_bindings.nimble`, then tag it `v0.X.0` and create its GitHub release.
- [ ] PR to [status-go](https://github.com/status-im/status-go) bumping sds-go-bindings to `v0.X.0`.
- [ ] PR to [logos-delivery](https://github.com/logos-messaging/logos-delivery) bumping nim-sds to `v0.X.0`.

### Links
- [CHANGELOG](https://github.com/logos-messaging/nim-sds/blob/master/CHANGELOG.md)
