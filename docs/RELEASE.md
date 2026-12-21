# Releasing Duvel

Build on an Apple silicon Mac and upload the ZIP with GitHub CLI. GitHub Actions stays disabled. The app uses an ad hoc signature, so this process needs no paid Apple Developer account. It does not notarize the app.

Run the sections in order from the repository root in the same Terminal session. Stop if a command fails. The example below prepares **0.0.2** after [0.0.1](https://github.com/RealDyllon/duvel/releases/tag/v0.0.1).

## 1. Prepare the release

Check the [build requirements](../README.md#build-from-source), including the exact Homebrew versions. Install GitHub CLI with `brew install gh` if needed. Run `gh auth login` if you haven't signed in.

```sh
version=0.0.2
build=2
tag="v$version"
repo=RealDyllon/duvel
asset="Duvel-$version-arm64.zip"
gh auth status
git remote get-url origin
git fetch origin --tags
git status -sb
git var GIT_AUTHOR_IDENT
git var GIT_COMMITTER_IDENT
git tag -l "$tag"
```

Start on a clean, up-to-date `main` with all intended changes committed. Confirm the remote points to RealDyllon/duvel, both identities are safe to publish, and the tag lookup prints nothing. Use the GitHub noreply email for public commits. Increment the integer build number for each release.

```sh
plutil -replace CFBundleShortVersionString -string "$version" App/Info.plist
plutil -replace CFBundleVersion -string "$build" App/Info.plist
plutil -lint App/Info.plist
git diff -- App/Info.plist
git commit -m "Release Duvel $version" -- App/Info.plist
commit=$(git rev-parse HEAD)
git log -1 --format=fuller "$commit"
```

## 2. Build from the release commit

libmpv embeds absolute build paths. Use a fresh directory under `/private/tmp` to keep your home directory out of the binary. Exporting the commit also excludes untracked files and isolates the build from Xcode.

```sh
work=$(mktemp -d /private/tmp/duvel-release.XXXXXX)
echo "$work"
git archive --format=tar -o "$work/source.tar" "$commit"
tar -xf "$work/source.tar" -C "$work"
(cd "$work" && ./build.sh)
```

The first build downloads the pinned mpv source and build tools. Run the smoke tests one at a time from a logged-in desktop. Each uses its own test app.

```sh
(cd "$work" && ./build.sh --smoke)
(cd "$work" && ./build.sh --direct-smoke)
(cd "$work" && ./build.sh --dav-smoke)
```

## 3. Package and check the download

Keep the app bundle at the top level of the ZIP. Verify the extracted copy so the checks cover exactly what people download.

```sh
zipfile="$work/$asset"
ditto -c -k --norsrc --keepParent "$work/.build/Duvel.app" "$zipfile"
ditto -xk "$zipfile" "$work/verify"
app="$work/verify/Duvel.app"
plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist"
plutil -extract CFBundleVersion raw "$app/Contents/Info.plist"
file "$app/Contents/MacOS/Duvel"
codesign --verify --deep --strict --verbose=2 "$app"
grep -railF "/Users/$(id -un)/" "$app"
shasum -a 256 "$zipfile"
```

Confirm both versions, an arm64 executable, and a valid signature. The home-path search should print nothing (grep exits 1 for no matches). Investigate matches or read errors before publishing. Open the extracted app and test playback with a known Dolby Vision clip. Signature verification alone does not test playback or Gatekeeper approval.

## 4. Publish

Review the commits since the last release. Edit the notes file to describe the user-visible changes before uploading. Keep the checksum and installation link.

```sh
git log --oneline "$(git describe --tags --abbrev=0 "$commit")..$commit"
digest=$(shasum -a 256 "$zipfile" | awk '{print $1}')
notes="$work/notes.md"
cat > "$notes" <<NOTES
Requires macOS 15 or later on Apple silicon. Download **$asset**.

This build is ad hoc signed and has not been notarized by Apple.
[Installation and first launch](https://github.com/$repo/blob/$tag/README.md#install)

SHA-256: \`$digest\`
NOTES
nano "$notes"
```

The next commands publish the source, tag, and release publicly. Confirm `HEAD` still matches the tested commit. Push the branch and tag together, then require GitHub to use that tag.

```sh
test "$(git rev-parse HEAD)" = "$commit" &&
  git tag "$tag" "$commit" &&
  git push --atomic origin main "refs/tags/$tag" &&
  gh release create "$tag" "$zipfile" --repo "$repo" --verify-tag \
    --title "Duvel $version" --notes-file "$notes"
```

## 5. Verify the public release

```sh
gh release view "$tag" --repo "$repo" --json url,isDraft,tagName
gh release download "$tag" --repo "$repo" --pattern "$asset" --dir "$work/download"
cmp "$zipfile" "$work/download/$asset" && echo "Download matches the local ZIP"
```

Check that the release is public, the tag is correct, and the download matches. After verification, remove the temporary directory printed in step 2 when you no longer need the build files.

If uploading fails after the tag was pushed, inspect `gh release view` and the remote tag first. If the release is missing, retry only `gh release create` with the same verified ZIP. If a draft exists, finish it in GitHub. Never move a published tag to a different build. Use a new patch version for a corrected binary.
