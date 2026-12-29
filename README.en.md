# uGit

[简体中文](README.md) | **English**

A native Git client for macOS, written in Swift. It runs the `git` already on your Mac.

- **Changes and commits**: stage and discard by file or by line, unified and split diffs, commit messages drafted by your own model
- **History and graph**: a commit list and Git Graph that stay smooth in large repositories, plus history rewriting, cherry-picks, tags and stashes
- **Worktrees and cleanup**: manage worktrees, find merged branches and worktrees, and remove them after you confirm, with undo
- **GitHub and Gitea**: sign in to view and handle pull requests, issues and CI
- **`ugitctl` and an AI skill**: coding agents send a commit to uGit, and it lands only after you review it

Installer links are in the [update feed](https://uozi-apps.oss-cn-shenzhen.aliyuncs.com/uGit/appcast.xml). uGit needs macOS 26 or later on Apple silicon. The interface is in Simplified Chinese.

## Build from source

Requires Xcode 27 or later.

```sh
git clone https://github.com/uozi-tech/uGit.git && cd uGit
make build    # unsigned Debug build in build/DerivedData/Build/Products/Debug/uGit.app
make test     # all tests
```

Unsigned builds have no iCloud or shared keychain, so AI provider settings stay on the Mac. To sign, replace `DEVELOPMENT_TEAM`, the bundle ids, and the iCloud container and keychain groups in `uGit/uGit.entitlements` with your own. To distribute a Release build, also point `SUFeedURL` and `SUPublicEDKey` in `uGit/Info.plist` at your own update feed, and set your own GitHub OAuth App in `Config/OAuth.local.xcconfig`.

## Cross-platform core

`Packages/GitKit` and `Packages/HostingKit` have no UI. The `ugit-core` command line wraps them for other programs on macOS, Linux and Windows x64. See [`docs/ugit-core.md`](docs/ugit-core.md) (Chinese) for the protocol and build steps.

## Contributing

See [`CONTRIBUTING.md`](CONTRIBUTING.md). This repository is synced from an internal one, so some planning documents mentioned in code comments are not included.

## License

[Apache License 2.0](LICENSE). Third-party components are listed in [`ThirdPartyNotices.md`](uGit/Resources/ThirdPartyNotices.md). The license does not grant trademark rights to the uGit name or icon; replace them if you distribute a modified version.
