# Distributing a project

Open a project's menu and choose **Distribute…**. Select **roothide**,
**rootless**, or both, then tap **Build**. A `.deb` project runs a separate
release build for each selected target, in order, with its own progress and
result. The latest step expands automatically; tap a step to open or close its
300-point scrollable log. Elapsed time is shown in whole seconds, or minutes
and seconds from one minute onward. The step counter changes only when the
build moves to a different step or starts a new attempt. Long-press to select
and copy text; line numbers are not copied. Errors are red. Tap a red line
number or **Next Error** to locate and highlight an error in the current log,
without opening a source file. Scrolling up or selecting
text pauses live following. **Back to Latest** resumes it. Inline logs show
up to 2,000 lines per step; `…` ▸ **Share Full Log** shares the entire batch,
including earlier attempts. **Stop** cancels the active build and
leaves any remaining targets unstarted; **Retry** runs only the targets that
have no successful package. **Distribute** shares one completed `.deb` at a
time, or publishes the successful packages together. It does not install a
`.deb`. An `.ipa` project still chooses Debug or Release instead of a target.

You can build the same version again without a warning or a version bump.
**Packages** lists the release builds still available for the project's
current version (the newest available version per target in a workspace).
The existing build retention policy still applies.
Each row shows its build time and whether it is **Built**, **Shared**, or
**Published**. Share a package from its row or select packages to publish
together; two builds with the same repository filename cannot both be
selected. Swipe left and tap **Remove** to delete that local `.deb` and
its artifact record. This does not uninstall the package or remove a published
copy, and it leaves build logs and dSYMs in place.

## Publishing to a package repository

A package repository is an APT source in a GitHub repository of the user's,
indexed by GitHub Actions and served by GitHub Pages at
`https://<owner>.github.io/<name>/`. Settings ▸ Git ▸ Publishing (or the
GitHub welcome page) creates one from Luros's template, laid out after
owngoal-dev/owngoal-packages, or links one the user has, adding what the
template has and it lacks. Its clone is a workspace project, which its own
conversation maintains (the agent's `luros-package-repository` skill).

Once a release build succeeds, **Distribute ▸ Publish to Repository** on the
build page, or **Publish to Repository** under the first page's Packages,
publishes it: each package, checked against its digest as Share Package
checks it, goes into the repository's `debs/` as
`<Package>_<Version>_<Architecture>.deb`, is committed and pushed, and the
workflow indexes it; sources that added the address see it within a few
minutes. Publishing the same package again does nothing; a different
package under a published version is refused, so raise the version first.
With no repository linked yet, Publish to Repository opens Settings ▸ Git
over the page instead: Publishing there creates or links one, after Sign In
with GitHub when there is no account yet. Close Settings and publish again;
the build stays as it was.

A conversation publishes release builds it has made without building them
again: asked to, it calls `luros_package_publish` with those builds, which
go in together — the roothide and the rootless package of one version in one
commit —, each held to the digest its build recorded, and none goes in if
one has changed. In Strict mode it asks first, naming the repository and
every package with its digest; in every mode it publishes only what the user
asked for or agreed to.

## Pushing a package icon

The **Package Icon** row appears in **Distribute…** only when the project
has a valid icon at `Distribution/<last part of package ID>.png`. For
example, `com.example.tweak` takes `Distribution/tweak.png`. It must be a
single-frame 256 × 256 PNG of at most 1 MiB, not a symbolic link. A project
with a build description uses its package ID without waiting for a build.
A workspace with a build script must have at least one available, verified
release build and all such builds must name the same package ID.

Open the row to preview the local icon and see the linked repository and
its destination path. **Choose Image…** fits the first frame, rotated to
its correct orientation, inside a 256 × 256 square with transparent padding.
It replaces the project's PNG only; it does not upload it. The input can
be up to 32 MiB and 64 million pixels.

**Push Package Icon…** checks the linked repository's default branch.
If the exact PNG is already there, nothing is written. Otherwise the app
shows the repository, branch and `images/<last part of package ID>.png`
and asks before adding or replacing it. If another change gets there
first, check again before pushing. Only the icon is pushed; the project,
its origin, built packages, and GitHub Releases are not changed.

A repository using an older template may need **Update Repository…** in
Settings ▸ Git ▸ Publishing before GitHub Pages serves `images/`. Pushing
the file does not set `package.icon` or change the `Icon` field of any
`.deb`. Set the icon URL in the package description or the workspace's
build when you want a package manager to use it.

## Publishing to a GitHub Release

Some package sources do not take committed packages: owngoal-dev's shared
source, owngoal-dev/owngoal-packages, names GitHub repositories and indexes
each one's newest stable **GitHub Release**, serving the `.deb` files from
it. **Publish to GitHub Release**, in the build page's Distribute menu,
publishes the completed release packages there,
exactly as their builds made them, so the release carries the device's own
packages, whose dSYMs Luros keeps to symbolicate their crashes. Never build
the package a second way for a release, such as a GitHub Actions workflow
that rebuilds it: that build drifts from Luros's and keeps no dSYM.

- The release goes to the repository the project's GitHub remote names
  (`origin` first); a project with none asks for `owner/name`.
- Its tag is `v` and the version (`v1.0.2`), at the project's current
  commit, which must already be pushed there: commit, push, then publish. A
  version holding anything but letters, digits, periods, hyphens and
  underscores cannot name a release. All the selected packages must be one
  version.
- The confirmation names the tag, the repository, the commit and every
  package. Luros then makes the release as a draft, uploads each package
  and a `SHA256SUMS` of every package on the release, and publishes it, not
  as a pre-release, so a source that takes the newest stable release picks
  it up. Open Release shows it on GitHub.
- A release of that tag that exists already is filled in: a package of the
  same name and bytes is left as it is, `SHA256SUMS` is written again when
  it changes, and notes it has are kept. A package already there with other
  bytes is refused before anything is uploaded; raise the version and build
  again.
- A tag GitHub has at another commit is never moved: release a new version
  from this commit instead. A release GitHub keeps immutable takes no new
  file once published.
- Without a GitHub sign-in it opens Settings ▸ Git, where Sign In with GitHub
  is. A release cut off part way stays a draft on GitHub; publishing the same
  version again fills it in and publishes it.

A conversation does the same with `luros_package_release`, in the project's
own chat: the release builds of one version, to the repository the user
names or the project's own on GitHub. In Strict mode it asks first, naming
the repository, the tag, the commit and every package with its digest; in
every mode it releases only what the user asked for or agreed to.

## Before distributing

The distribution page no longer runs a separate preflight or asks for
confirmation before building. Each build still validates its inputs and
verifies the package it produces. The agent can run
`luros_project_check_distribution` separately for advice on template
metadata, placeholder identifiers and app icons.

The project must have a valid `luros-project.json`, an SDK and toolchain binding,
and architectures for the chosen bootstrap — or be a workspace that declares its
own build script (`external`; see the agent's luros-external-build skill). A manifest
with no `build`, and a workspace with no script, have nothing to package:
**Distribute…** in the menu is disabled and says which is missing, and the
distribution page, if it is open when that is found, offers no target and says
the same.

## Workspaces

A workspace keeps its own build: Build runs its script once for the chosen
target, with `LUROS_CONFIGURATION=release` and that target's
`LUROS_BOOTSTRAP`, `LUROS_ARCHITECTURE` and `LUROS_PREFIX`, whatever this
device runs. Its script writes the one `.deb`; Luros reads its control file,
requires the target's architecture and registers it as for any build. There is
no description to check before, so `luros_project_check_distribution` only says
whether the script is declared and valid. The release build reads the package it
wrote and lists, under the outcome and among the agent's build diagnostics:

- `distribution.package.id.local`: the package ID starts `local.luros.`.
- `distribution.package.id.differs`: the other target's latest release package
  has another ID.

They are warnings, as above; the package can still be shared and published.

For a project luros-build builds, use its existing build and packaging description:

- Declare each target's actual architectures and bootstrap dependencies.
- Keep package layout paths logical. The packager maps rootless paths under
  `/var/jb` and writes roothide's unprefixed relocatable layout. The package
  architecture is `iphoneos-arm64` or `iphoneos-arm64e`, respectively.
- Declare maintainer scripts in `package.maintainerScripts` only when needed.
  Refer to bootstrap paths with `@PREFIX@` and real system paths with `@ROOTFS@`.
  The packager substitutes these per target and checks every script with `sh -n`.
- Use the typed `luros_project_build` tool with `configuration: "release"` and an explicit
  `bootstrap: "roothide"` or `"rootless"` when asking the agent to build a
  distribution. Omit bootstrap for an ordinary build for the current device.
- Do not create a second packaging script that bypasses these checks. Never
  rename or copy one target's package and call it the other target.

The wire remains the existing `buildStart` operation, with an optional bootstrap
field; old requests retain their current-device behavior. Each target has its
own task, build directory, artifact ID and dSYMs. The worker reads the finished
Debian archive back, validates its structure and package identity/architecture,
checks the bytes against the recorded digest, then publishes the artifact.
The build page checks the digest again before it shares or publishes the package.

Builds retain the existing cancellation, on-demand session-host lifecycle and
resumption behavior. A distribution page itself is transient; if it is closed
or the app exits, its already completed artifacts remain in the normal Builds
folder. It does not modify project source, install packages or change the
current toolchain selection.
