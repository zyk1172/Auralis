# Local configuration

This directory intentionally contains no credentials. Runtime secrets must be stored by
`SecurityKit` in the system Keychain. Never add API keys, authenticated URLs, server tokens,
or exported Keychain values to this repository.

## Local build settings

`Base.xcconfig` is shared and tracked; it optionally includes the git-ignored
`Local.xcconfig`:

```sh
cp Config/Local.example.xcconfig Config/Local.xcconfig
# then set DEVELOPMENT_TEAM to your own Apple Developer Team ID
```

Keep `DEVELOPMENT_TEAM` out of `Auralis.xcodeproj`: CI regenerates the project with
XcodeGen and fails when the committed `project.pbxproj` drifts from `project.yml`, so a
team ID written by Xcode's signing UI breaks the build.
