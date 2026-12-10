# Releasing to RubyGems

Running the release workflow manually requires write access to this repository.

## One-time setup

Create a GitHub environment named `release`. Under **Deployment branches and tags**, choose **Selected branches and tags** and add `main` as a branch rule.

As an owner of `langsmith-sdk` on RubyGems.org, add a [trusted publisher](https://guides.rubygems.org/trusted-publishing/) with owner `airopshq`, repository `langsmith-ruby-sdk`, workflow filename `release.yml`, and environment `release`.

## Publish a version

1. Add release notes under `Unreleased` in `CHANGELOG.md` on `main`.
2. In GitHub, go to **Actions → Release gem → Run workflow** on `main` and choose a patch, minor, or major bump. The workflow updates the gem version, lockfile, and changelog on a new branch.
3. Use **Open release PR** in the workflow summary to create the pull request. Review and merge it to run RSpec, build the gem, push a `v<version>` tag, and publish `langsmith-sdk` to RubyGems.org.

## Retry publishing

For a transient failure, rerun the failed job on the original workflow run. If tests or packaging need a fix, merge the fix into `main` and choose `retry-current` in **Actions → Release gem → Run workflow** on `main`. This builds and tests the current version and publishes it if it is still unpublished.

If the version is already tagged on another commit, rerun the original release to publish that commit. To release a different commit after the tag exists, prepare a new version.
