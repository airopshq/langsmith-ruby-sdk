# Releasing to RubyGems

Running the release workflow manually requires write access to this repository.

## One-time setup

Create a GitHub environment named `release`. Under **Deployment branches and tags**, choose **Selected branches and tags** and add `main` as a branch rule.

As an owner of `langsmith-sdk` on RubyGems.org, add a [trusted publisher](https://guides.rubygems.org/trusted-publishing/) with owner `airopshq`, repository `langsmith-ruby-sdk`, workflow filename `release.yml`, and environment `release`.

## Publish a version

1. Add release notes under `Unreleased` in `CHANGELOG.md` on `main`.
2. In GitHub, go to **Actions → Release gem → Run workflow** on `main` and choose a patch, minor, or major bump. The workflow updates the gem version, lockfile, and changelog in a release pull request.
3. Merge the release PR. The workflow runs RSpec, builds the gem, pushes a `v<version>` tag, and publishes `langsmith-sdk` to RubyGems.org. If publishing fails, rerun the failed job on the same commit.

GitHub's **Allow GitHub Actions to create and approve pull requests** setting enables automatic PR creation. If the organization disables it, use the **Open release PR** link in the workflow summary. GitHub may ask a maintainer to approve CI for a PR opened by the workflow.
