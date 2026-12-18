# Docker images auto updater

[![Build Status](https://github.com/wodby/images/workflows/Update/badge.svg)](https://github.com/wodby/images/actions)

Automated commits and annotated tags use `Wodby Robot <robot@wodby.com>`,
the Git identity associated with [wodbot](https://github.com/wodbot).
`WODBOT_GIT_NAME` and `WODBOT_GIT_EMAIL` override this identity for update jobs.
The updater sets both author and committer without changing global Git configuration.

## Image revisions

For images that package upstream software, tags separate the upstream software
version from the Wodby image revision. Wodby software such as Edge Alpine and
Backup uses its own semantic product versions for both Git and Docker tags.
Edge 3.x and 2.x identify different runtime compatibility contracts. These
repositories do not use the image revision sequence.

For packaged upstream software, choose a major/minor release line or an exact
upstream version. The first release uses `r0` everywhere: Git tag `r0` and, for example, Docker tags `11-r0`,
`11.4-r0`, and `11.4.2-r0`. Subsequent releases follow the counters below:

| Example Docker tag | Revision counter | Matching Git tag |
|--------------------|------------------|------------------|
| `wodby/mariadb:11-r102` | Repository release 102 | `11-r102` |
| `wodby/mariadb:11.4-r102` | Repository release 102 | `11.4-r102` |
| `wodby/mariadb:11.4.2-r0` | First revision of exactly 11.4.2 | `11.4.2-r0` |

These illustrative aliases all point to the primary Git release tag `r102`'s
commit. A major alias selects the supported minor line designated for that major.
Development variants retain their qualifier, such as `wodby/php:8.5-dev-r102`
and `wodby/php:8.5.10-dev-r0`. Images without an upstream-version prefix use the
repository release directly, such as `wodby/sshd:r102`.

- Git release tags are `r0`, `r1`, `r2`, and so on. The counter increases per repository
  and is shared by its runtime versions, variants, and architectures.
  Major/minor Docker tags use this counter. It never resets when an upstream
  version changes. Numbers can have gaps.
- Full-version tags start at `r0` for each exact upstream version. The next
  repository release containing that same version uses `r1`, and so on. A new
  upstream version starts at `r0` again. Variants and architectures share the
  counter. Failed release attempts can leave gaps; retries reuse their number.
- Alias tag descriptions use the primary release notes to explain what changed.
- After the images and any versioned aliases publish successfully, CI creates one
  GitHub Release named after the primary tag, such as `r2`, with its annotated tag
  notes. Versioned aliases do not get separate GitHub Releases. Retrying a workflow
  preserves an existing published release; a manually prepared draft needs review.
- Every published versioned revision tag gets a matching annotated Git alias
  pointing to the primary release commit. Only primary Git tags trigger builds.
  Dropping a major or minor line stops new releases for it; existing Docker and
  Git revision tags remain available.
- Each new image release gets a new revision, including releases that adopt
  dependency or security fixes without changing the upstream software version.
  CI retries do not allocate another revision.
- Revisions identify releases; they do not indicate compatibility. Review the
  release notes before upgrading. Breaking configuration, permission, storage,
  or startup changes require explicit migration instructions.
- Published revision tags must not be reassigned to different image contents.
  Pin an image digest when the exact artifact must be enforced independently
  of registry tag settings. Floating tags such as `11.4` and `latest` remain mutable.
- Previously published image tags remain available. Parent-image and Docker4X updates
  accept both formats, prefer published revisions for the selected runtime and
  variant, and never automatically move from a revision back to a legacy tag.
  A major/minor revision tag such as `11.4-r102` counts only when the image's
  GitHub repository has the release tag `r102`; a revision tag pushed to Docker
  Hub without one, for example by hand, is ignored.

Upstream version formats differ. PostgreSQL `17.11` and Squid `7.6` are complete
versions, so `17.11-r0` and `7.6-r0` use the full-version counter; `17-r102` and
`7-r102` use the repository counter. Supabase PostgreSQL uses its complete bundle
version, such as `17.6.1.136-r0`. WordPress initial releases named `7.2` use
`7.2.0-r0` for the exact version, keeping `7.2-r102` for the minor line.

## Multi-architecture publishing

Images built on separate amd64 and arm64 runners push per-architecture tags such
as `wodby/mariadb:11.4-amd64`, then combine them into one multi-arch image. Those
tags are shared by every workflow run, so an overlapping run can replace one
architecture before the combine step and publish a release that runs different
versions on amd64 and arm64.

Build jobs therefore push with `.github/actions/arch-image-push`, which records the
digest that push produced. Publish jobs run `.github/actions/arch-image-pins` before
combining. It sets `ARCH_IMAGE_PINS`, and the image Makefile resolves each
per-architecture source through it:

```make
arch-image = $(if $(ARCH_IMAGE_PINS),$(or $(shell cat '$(ARCH_IMAGE_PINS)/$(subst :,_,$(subst /,_,$(1)))' 2>/dev/null),$(error No digest of $(1) was pushed by this workflow run)),$(1))

buildx-imagetools-create:
	docker buildx imagetools create -t $(REPO):$(IMAGETOOLS_TAG) \
		$(call arch-image,$(REPO):$(TAG)-amd64) $(call arch-image,$(REPO):$(TAG)-arm64)
```

Outside CI the sources stay the per-architecture tags. In CI, a source that this run
did not push stops the publish job instead of combining another run's image.
Workflows also serialize runs of the same event and branch or tag
(`concurrency: ${{ github.workflow }}-${{ github.event_name }}-${{ github.ref }}`),
so an older `master` run cannot finish after a newer one and move floating tags
back. The event is part of the group because GitHub replaces a pending run with a
newer one, and a scheduled run must not replace a queued push run.

## Update reports

Email digests and consolidated reports include a **Grype Exception Warnings** section
when catalog image repositories contain configured `ignore` rules. Each warning shows
the repository, branch, complete rule scope, and configuration URL so exceptions can
be reviewed and removed after a fix is adopted. The report checks the default branch,
using the first conventional `.grype.yaml`, `.grype.yml`, `.grype/config.yaml`, or `.grype/config.yml` file. Custom config paths,
environment-only rules, and VEX files are not inspected. These are configured rules,
not confirmed matches from a vulnerability scan. Lookup and parsing errors appear in
the general warnings section.

Exceptions alone do not trigger an email; digests retain the existing update-event
and workflow/artifact-failure triggers. To generate a report locally, first install
its dependencies with `python -m pip install -r scripts/requirements.txt`.

## Vulnerability report

The `Vulnerability report` workflow (`.github/workflows/vulnerabilities.yml`) scans
the published images every day at 05:00 UTC, after the nightly updates and the image
builds they trigger. Builds do not wait for it: a nightly rebuild is how fixes reach
the images, so a vulnerability finding should never keep one from being published.

It scans what users pull: every catalog image's floating Docker Hub tags (such as
`latest`, `1.27` or `1.27-dev`) updated in the last 60 days, once per image digest
and architecture. Per-architecture, build, revision (`-r12`) and exact-version tags
and the `-macos` variants are skipped. Scans run on native amd64 and arm64 runners
with Grype and the image repository's `.grype.yaml`, if it has one.

High and critical findings with a fix are sorted into:

- **Fixed packages the published image lacks**: the image's own Alpine or Debian
  repositories offer the fixed package for that architecture, but the published
  image does not have it. The report runs the image and asks its package manager,
  so the answer matches what a rebuild would install.
- **Bundled components with a fixed version**: language packages and binaries,
  such as npm's bundled `tar` or the Go runtime in `gotpl`, listed once across all
  images. Update the component if we ship it; otherwise add a reviewed exception to
  the image repository's `.grype.yaml`.
- **Waiting for distribution packages**: the fix is not in the image's repositories
  yet, for example while Alpine's aarch64 repositories lag behind x86_64. Nothing to
  do; the next rebuild after the fix is published picks it up.
- **Could not check**: failed scans and package lookups.

Findings without a fix are only counted. The report is uploaded as the
`image-vulnerability-report` artifact and written to the job summary. It is emailed
only when the first two sections contain something that was not in the previous
day's report. Run it locally with:

```shell
python scripts/image_vulnerabilities.py plan --images wodby/go --shards 1
python scripts/image_vulnerabilities.py scan --arch arm64 --shard 0 --output results/arm64.json
python scripts/image_vulnerabilities.py report --results results
```

## Auto-updated images

### Alpine-based images

| Image             | Alpine version |
|-------------------|----------------|
| [wodby/mariadb]   | `3.22`         |
| [wodby/nginx]     | `3.23`         |
| [wodby/opensmtpd] | `3.23`         |
| [wodby/vinyl]     | `3.22`, `3.23` |
| [wodby/squid]     | `3.24`         |
| [wodby/rsyslog]   | `3.24`         |

Images that render configuration templates pin their own [wodby/gotpl] release with
`ARG GOTPL_VERSION` in each Dockerfile; `wodby/alpine` does not include gotpl. The
updater moves every pin to the newest gotpl release that has amd64 and arm64 builds,
in one commit without a release. The next image release ships it and adds
`gotpl updated from X to Y` to its notes. A gotpl update still unreleased after 7 days
is released on its own. Images without the pin are not affected.

### Images based on official images (or forks)

- Minor/patch version update
- Rebuild against updated base image
- New image revision released on version update
- New image revision released on Alpine Linux update
- New `wodby/alpine` revision when tested package upgrades fix known CVEs. All
  supported variants and architectures are compared with the last revision using
  one vulnerability database snapshot. Digest-only changes do not trigger releases.
  Release notes list package versions and CVEs; release builds verify those fixes.

| Image             | Upstream (base image) | Versions                               |
|-------------------|-----------------------|----------------------------------------|
| [wodby/alpine]    | [alpine]              | `3.25`, `3.24`, `3.23`, `3.22` |
| [wodby/apache]    | [_/httpd]             | `2.4`                                  |
| [wodby/memcached] | [_/memcached]         | `1`                                    |
| [wodby/mysql]     | [_/mysql]             | `9.7`, `8.4`                           |
| [wodby/node]      | [node]                | `26`, `24`, `22`                       |
| [wodby/php]       | [_/php]               | `8.6`, `8.5`, `8.4`, `8.3`, `8.2`      |
| [wodby/postgres]  | [_/postgres]          | `19`, `18`, `17`, `16`, `15`, `14`     |
| [wodby/supabase-postgres] | [supabase/postgres] | `17` |
| [wodby/python]    | [python]              | `3.15`, `3.14`, `3.13`, `3.12`, `3.11` |
| [wodby/go]        | [_/golang]            | `1.27`, `1.26`                         |
| [wodby/rust]      | [_/rust]              | `1`                                    |
| [wodby/dotnet]    | [dotnet/aspnet]       | `10.0`                                 |
| [wodby/odoo]      | [_/odoo]              | `20.0`, `19.0`, `18.0`                 |
| [wodby/redmine]   | [_/redmine]           | `7.0`, `6.1`                           |
| [wodby/senaite]   | [_/ubuntu]            | `22.04`                                |
| [wodby/discourse] | [discourse/base]      | `release` (monthly), `2026.7` (ESR)    |
| [wodby/valkey]    | [valkey/valkey]       | `9.2`, `9.1`, `9.0`, `8.1`, `8.0`, `7.2` |
| [wodby/redis]     | [redis]               | `8.12`, `8.10`, `8.8`, `8.6`, `8.4`, `8.2`, `7.4` |
| [wodby/ruby]      | [ruby]                | `4.0`, `3.4`, `3.3`                    |
| [wodby/rabbitmq]  | [rabbitmq]            | `4.4`, `4.3`, `4.2`                    |

Supabase PostgreSQL is monitored for newer bundles within its pinned major version and for changes to the pinned tag digest. Updates produce manual-review report events; they do not automatically change the image or create releases because initialization SQL and backup compatibility must be validated together.

### Descendant images

`wodby/backup` follows the published `wodby/alpine:3-rN` revisions. A newer
parent revision, including one with package security fixes, produces a Backup
semantic patch release. Release notes include the parent's changes, and release
builds use that exact digest-pinned parent revision. Changes to the floating
`wodby/alpine:3` digest only rebuild Backup's `latest` tag.

The updater publishes the parent-pin commit and annotated product tag together.
Backup's release workflow tests the image, publishes its Docker tag, then creates
a GitHub Release with the same version. Failed builds can retry the existing tag.

- Rebuild against updated base image
- Update the base image revision
- New release using the image revision or product version format

| Image                 | Upstream (base image) | Versions                   |
|-----------------------|-----------------------|----------------------------|
| [wodby/edge-alpine]   | [wodby/nginx]         | `1.31`                     |
| [wodby/adminer]       | [wodby/php]           | `8.4-apache`               |
| [wodby/drupal-php]    | [wodby/php]           | `8.5`, `8.4`, `8.3`, `8.2` |
| [wodby/drupal]        | [wodby/drupal-php]    | `8.5`, `8.4`, `8.3`, `8.2` |
| [wodby/drupal-cms]    | [wodby/drupal-php]    | `8.4`                      |
| [wodby/matomo]        | [wodby/php]           | `8.4`, `8.2`, `8.4-apache` |
| [wodby/matomo-php]    | [wodby/php]           | `8.4-apache`               |
| [wodby/mautic]        | [wodby/php]           | `8.4-apache`               |
| [wodby/mautic-php]    | [wodby/php]           | `8.4-apache`               |
| [wodby/moodle]        | [wodby/php]           | `8.4`                      |
| [wodby/moodle-php]    | [wodby/php]           | `8.4`                      |
| [wodby/webgrind]      | [wodby/php]           | `8.2`                      |
| [wodby/wordpress-php] | [wodby/php]           | `8.5`, `8.4`, `8.3`, `8.2` |
| [wodby/wordpress]     | [wodby/wordpress-php] | `8.5`, `8.4`, `8.3`, `8.2` |
| [wodby/xhprof]        | [wodby/php]           | `8.2`                      |
| [wodby/laravel-php]   | [wodby/php]           | `8.5`, `8.4`, `8.3`, `8.2` |

### Product updates in repository workflows

Products can run the shared `product-base-update` action in their own repository.
This keeps checkout access, logs, and release publication inside that repository.
The action follows published parent revisions within the configured runtime line;
it never selects a new Node, PHP, or other runtime major version.

The product opts in with `.image-release-format` containing `semver` and a
`base-images.mk` with `BASE_IMAGE_VERSION`, `BASE_IMAGE_REVISION`, and digest pins
for both the floating runtime line and its selected revision. Its build must use
the revision pin. An initial annotated semantic release must already exist.

Run the action from a clean checkout of the default branch with full Git history:

```yaml
permissions:
  contents: write
  actions: write
steps:
  - uses: actions/checkout@v7
    with:
      ref: ${{ github.event.repository.default_branch }}
      fetch-depth: 0
  - uses: wodby/images/.github/actions/product-base-update@master
    with:
      publication-workflow: build.yml
      publish: 'true'
```

Pin the action to a reviewed commit for reproducible workflow behavior. Serialize
scheduled and manual runs with a workflow concurrency group. Omit `publish` for a
preview that resolves the next parent revision without changing files or Git state.
The repository token needs permission to push to the default branch and create tags.

A newer parent creates an annotated product patch tag with the parent's release
notes, pushed atomically with the pin commit. The action explicitly dispatches the
publication workflow because repository-token pushes do not start other workflows.
The publication workflow must accept `workflow_dispatch` on a tag, test the images,
and publish all variants before calling `image-release` with `release-format: semver`.
Retries reuse the existing product tag; active runs and published releases are
preserved. Parent lookup failures leave the checkout unchanged.

### Version updates from upstream other than the base image

- Minor/patch version updates
- New release using the image revision or product version format

| Image                 | Upstream                | Versions                                 |
|-----------------------|-------------------------|------------------------------------------|
| [wodby/adminer]       | [vrana/adminer]         | `6`                                      |
| [wodby/cachet]        | [CachetHQ/Cachet]       | `2`                                      |
| [wodby/drupal]        | [drupal]                | `12`, `11`, `10`                         |
| [wodby/drupal-cms]    | [drupal-cms]            | `2`                                      |
| [wodby/mariadb]       | [mariadb]               | `12.3`, `11.8`, `11.4`, `10.11`          |
| [wodby/matomo]        | [matomo-org/matomo]     | `6`, `5`                                 |
| [wodby/mautic]        | [mautic/mautic]         | `7`                                      |
| [wodby/moodle]        | [moodle/moodle]         | `5.3`                                    |
| [wodby/nginx]         | [nginx]                 | `1.31`, `1.30`                           |
| [wodby/prometheus]    | [prometheus/prometheus] | `3.13`                                   |
| [wodby/vinyl]         | [vinyl-cache/vinyl-cache] | `9.1`, `6.0`                             |
| [wodby/webgrind]      | [jokkedk/webgrind]      | `1`                                      |
| [wodby/wordpress]     | [wordpress]             | `7`                                      |
| [wodby/xhprof]        | [longxinH/xhprof]       | `2`                                      |
| [wodby/solr]          | [apache/solr]           | `10`, `9`                                |
| [wodby/zookeeper]     | [apache/zookeeper]      | `3.9`                                    |
| [wodby/openclaw]      | [openclaw/openclaw]     | rolling (`latest` CalVer)                |
| [wodby/t3code]        | [pingdotgg/t3code]      | `0`                                      |
| [wodby/rustdesk]      | [rustdesk/rustdesk-server] | `1`                                   |
| [wodby/frp]           | [fatedier/frp]          | `0.72`                                   |
| [wodby/netbird]       | [netbirdio/netbird]     | `0`                                      |

NetBird follows NetBird's whole 0.x line and the dashboard's v2.x line, as
NetBird's own self-hosting guide does. Its updater takes the newest server
release that also has a relay image and the newest dashboard release, and
resolves every digest in `base-images.mk` (the Debian base and NetBird's server,
relay and dashboard images) before editing anything. A new release of either, or
a rebuilt tag of any input, releases a new image revision; the image's tests
connect two NetBird clients through the server before it is published.

FRP follows stable patches within 0.72 and releases only after the Linux amd64
and arm64 archives are available. Its workflow and local build default advance
together; new minor lines require review because FRP is pre-1.0.

OpenSMTPD follows the Alpine 3.23 community package for both architectures.
New upstream versions, portable patches (`_pN`), and packaging revisions (`-rN`)
produce an image revision using the exact package pin in `.opensmtpd-package`.
Package updates wait until the image supports that pin; existing parent-image
updates continue during rollout. Major versions and Alpine branch changes
require review.

### Docker4X projects

Update image revision tags in active and commented `.env` entries, including
test fixtures. Each runtime and variant is checked against its own published
revisions, so alternatives can catch up even when the active tag is current.
Docker4X test fixtures use `*_IMAGE_REVISION` for the image release suffix; the
updater also accepts legacy `*_STABILITY_TAG` variables in older checkouts.

| Project                  |
|--------------------------|
| [wodby/docker4drupal]    |
| [wodby/docker4php]       |
| [wodby/docker4python]    |
| [wodby/docker4ruby]      |
| [wodby/docker4wordpress] |
| [wodby/docker4laravel]   |

### Tooling projects

Update runtime versions within the configured compatibility line.

| Project       | Runtime | Policy |
|---------------|---------|--------|
| [wodby/gotpl] | Go      | Patch updates only; EOL lines are reported for manual migration |

### Edge runtime dependencies

[wodby/edge-alpine] maintains 3.x on its default branch and 2.x on
`release/edge-2.x`, with independent patch versions. The 2.x branch publishes
versioned Docker tags and its `2.x` alias; only the default 3.x branch updates
Docker `latest`. The shared GitHub release publisher explicitly disables Latest
for Edge 2.x releases.

Every day, both branches take updates of NGINX 1.31, the Go 1.26 builder image,
lego on its current major line (5.x on 3.x, 4.x on 2.x), s6-overlay 3.x, and
gotpl 0.6.x. Only 3.x builds confd: Wodby's fork [wodby/confd], on its current
minor line. 2.x keeps its host-provided confd and etcd v2 integration. A newer
lego major or confd minor is reported for review and never adopted
automatically; gotpl advances only to releases descended from its current source
pin.

Branch updates are not releases. Customers update Edge release by release, and
each update restarts the node's ingress, so the updater tags a release only for
security:

- It scans the latest release of the line and the branch image (`latest` for
  3.x, `2.x` for 2.x) with Grype, using the repository's Grype configuration,
  and considers High and Critical vulnerabilities that have a fix.
- A vulnerability counts when the branch image no longer has it, or when the
  updater can raise the vulnerable Go module in the lego build to its fixed
  version through `LEGO_GO_MODULES`. confd's dependencies are fixed by releasing
  [wodby/confd], which the branch then picks up.
- With at least one counted vulnerability, it tags the branch as the next patch
  release. The release notes list the fixed vulnerabilities, followed by every
  dependency change since the previous release.
- Vulnerabilities that neither applies to, such as the Go standard library, a
  confd dependency or a fix on a new major line, are reported for review.

Overrides are dropped once the pinned lego release requires the same or a newer
version of the module, or no longer uses it. Validation runs skip the
scan. Every release still waits for the Edge build, runtime tests, and
vulnerability scan in its repository.

### Workspace agents

[wodby/workspace-agents] bundles coding agent tools for development workspaces. The updater runs the repository's own
`scripts/update.sh`, which pins Claude Code's stable release and the latest Codex, opencode and ripgrep releases with
verified checksums. Any version change is pushed to `master` together with a new patch release in one atomic push. The
release notes list the updated tools.

- A checksum change without a version change stops the update for review, because an upstream asset was replaced.
- The first release is tagged by hand; until then the updater only reports that it is waiting.
- Adding tools and major-version changes are manual.

Not automated:

- Adding new minor/major version
- Moving gotpl to a new Go minor line
- Rebase to a new major Alpine version
- Switching the latest version

[adoptium/containers]: https://github.com/adoptium/containers

[alpine]: https://github.com/gliderlabs/docker-alpine

[CachetHQ/Cachet]: https://github.com/CachetHQ/Cachet

[wodby/workspace-agents]: https://github.com/wodby/workspace-agents

[drupal]: https://github.com/drupal/drupal

[drupal-cms]: https://git.drupalcode.org/project/cms

[_/httpd]: https://hub.docker.com/_/httpd

[jokkedk/webgrind]: https://github.com/jokkedk/webgrind

[mariadb]: https://github.com/MariaDB/server

[openclaw/openclaw]: https://github.com/openclaw/openclaw

[pingdotgg/t3code]: https://github.com/pingdotgg/t3code

[rustdesk/rustdesk-server]: https://github.com/rustdesk/rustdesk-server
[netbirdio/netbird]: https://github.com/netbirdio/netbird

[prometheus/prometheus]: https://github.com/prometheus/prometheus

[matomo-org/matomo]: https://github.com/matomo-org/matomo

[mautic/mautic]: https://github.com/mautic/mautic

[moodle/moodle]: https://github.com/moodle/moodle

[memcached]: https://github.com/docker-library/memcached

[nginx]: https://github.com/docker-library/nginx

[node]: https://github.com/docker-library/node

[php]: https://github.com/docker-library/php

[postgres]: https://github.com/docker-library/postgres

[python]: https://github.com/docker-library/python

[valkey]: https://github.com/valkey-io/valkey-container

[redis]: https://github.com/docker-library/redis

[ruby]: https://github.com/docker-library/ruby

[rabbitmq]: https://github.com/docker-library/rabbitmq

[vrana/adminer]: https://github.com/vrana/adminer

[longxinH/xhprof]: https://github.com/longxinH/xhprof

[apache/solr]: https://github.com/apache/solr

[apache/zookeeper]: https://github.com/apache/zookeeper

[wodby/solr]: https://github.com/wodby/solr

[wodby/zookeeper]: https://github.com/wodby/zookeeper

[wodby/adminer]: https://github.com/wodby/adminer

[wodby/alpine]: https://github.com/wodby/alpine

[wodby/apache]: https://github.com/wodby/apache

[_/memcached]: https://hub.docker.com/_/memcached

[_/mysql]: https://hub.docker.com/_/mysql

[_/postgres]: https://hub.docker.com/_/postgres

[_/php]: https://hub.docker.com/_/php

[_/golang]: https://hub.docker.com/_/golang
[_/rust]: https://hub.docker.com/_/rust
[dotnet/aspnet]: https://mcr.microsoft.com/product/dotnet/aspnet/about
[_/odoo]: https://hub.docker.com/_/odoo
[_/redmine]: https://hub.docker.com/_/redmine
[_/ubuntu]: https://hub.docker.com/_/ubuntu
[discourse/base]: https://hub.docker.com/r/discourse/base

[valkey/valkey]: https://hub.docker.com/r/valkey/valkey

[vinyl-cache/vinyl-cache]: https://code.vinyl-cache.org/vinyl-cache/vinyl-cache

[wodby/cachet]: https://github.com/wodby/cachet

[wodby/docker4drupal]: https://github.com/wodby/docker4drupal

[wodby/docker4php]: https://github.com/wodby/docker4php

[wodby/docker4python]: https://github.com/wodby/docker4python

[wodby/docker4ruby]: https://github.com/wodby/docker4ruby

[wodby/docker4wordpress]: https://github.com/wodby/docker4wordpress

[wodby/docker4laravel]: https://github.com/wodby/docker4laravel

[wodby/gotpl]: https://github.com/wodby/gotpl

[wodby/drupal-php]: https://github.com/wodby/drupal-php

[wodby/edge-alpine]: https://github.com/wodby/edge-alpine
[wodby/confd]: https://github.com/wodby/confd

[wodby/laravel-php]: https://github.com/wodby/laravel-php

[wodby/drupal]: https://github.com/wodby/drupal

[wodby/drupal-cms]: https://github.com/wodby/drupal-cms

[wodby/mariadb]: https://github.com/wodby/mariadb

[wodby/matomo]: https://github.com/wodby/matomo
[wodby/matomo-php]: https://github.com/wodby/matomo-php

[wodby/mautic]: https://github.com/wodby/mautic
[wodby/mautic-php]: https://github.com/wodby/mautic-php

[wodby/moodle]: https://github.com/wodby/moodle
[wodby/moodle-php]: https://github.com/wodby/moodle-php

[wodby/memcached]: https://github.com/wodby/memcached

[wodby/mysql]: https://github.com/wodby/mysql

[wodby/nginx]: https://github.com/wodby/nginx

[wodby/node]: https://github.com/wodby/node

[wodby/openjdk]: https://github.com/wodby/openjdk

[wodby/opensmtpd]: https://github.com/wodby/opensmtpd

[wodby/rsyslog]: https://github.com/wodby/rsyslog

[wodby/frp]: https://github.com/wodby/frp

[fatedier/frp]: https://github.com/fatedier/frp

[wodby/openclaw]: https://github.com/wodby/openclaw

[wodby/t3code]: https://github.com/wodby/t3code

[wodby/rustdesk]: https://github.com/wodby/rustdesk
[wodby/netbird]: https://github.com/wodby/netbird

[wodby/php]: https://github.com/wodby/php

[wodby/postgres]: https://github.com/wodby/postgres

[wodby/prometheus]: https://github.com/wodby/prometheus

[wodby/python]: https://github.com/wodby/python

[wodby/go]: https://github.com/wodby/go
[wodby/rust]: https://github.com/wodby/rust
[wodby/dotnet]: https://github.com/wodby/dotnet
[wodby/odoo]: https://github.com/wodby/odoo
[wodby/redmine]: https://github.com/wodby/redmine
[wodby/senaite]: https://github.com/wodby/senaite
[wodby/discourse]: https://github.com/wodby/discourse

[wodby/valkey]: https://github.com/wodby/valkey

[wodby/redis]: https://github.com/wodby/redis

[wodby/ruby]: https://github.com/wodby/ruby

[wodby/rabbitmq]: https://github.com/wodby/rabbitmq

[wodby/vinyl]: https://github.com/wodby/vinyl

[wodby/webgrind]: https://github.com/wodby/webgrind

[wodby/wordpress-php]: https://github.com/wodby/wordpress-php

[wodby/wordpress]: https://github.com/wodby/wordpress

[wodby/xhprof]: https://github.com/wodby/xhprof

[wodby/squid]: https://github.com/wodby/squid

[wordpress]: https://github.com/WordPress/WordPress

[wodby/supabase-postgres]: https://github.com/wodby/supabase-postgres

[supabase/postgres]: https://github.com/supabase/postgres

## Base image updates

Image Makefiles consume `base-images.mk` to pass an exact `repository:tag@digest`
reference to Docker. The updater compares these digests instead of Docker Hub
timestamps. It resolves the actual build tag, including variants such as
`fpm-alpine`, `dev`, and `dev-macos`. Pins use the multi-platform image index.

Version and image-revision updates resolve all affected references before changing
the pins. A missing tag, invalid response, or failed lookup leaves the pin file
unchanged. Digest-only changes trigger rebuilds, but only when the amd64 or arm64
image changed: an index whose digest moved because another platform or an
attestation was replaced keeps its pin, so the image is neither rebuilt nor
released. An Alpine version change is detected by comparing the previous and new
pinned bases, so a release that is still building or failed is not announced
again by the next refresh. Backup creates a semantic patch
release only for a newer published Alpine image revision; other images retain
their version and Alpine release rules. A committed pin is a build input, not proof of a successful build; failed image builds can be
retried using the same commit and digest.

Images that only track application releases keep their existing update flow.

`wodby/mariadb` also publishes an `-ubuntu` variant, built in its `ubuntu`
directory on the official `mariadb` image. The variant has its own pin file,
`ubuntu/base-images.mk`, and its own version settings in the workflow
(`MARIADB118_UBUNTU` and the others), because the official image is published
some time after the source release the Alpine images are built from. The
MariaDB updater takes the newest exact version tag of the official image for
each release line: a newer version updates the setting and the pin and is
released, and a rebuilt image of the same version only refreshes the pin, which
rebuilds the variant. Updates of the source builds and of the variant found in
one run share one release.

`wodby/dotnet` builds on two Microsoft images per release line: the ASP.NET Core
runtime for ordinary images and the .NET SDK carrying the same runtime for `-dev`
images, both from mcr.microsoft.com. Its updater takes the newest release of each
line from Microsoft's release metadata, picks the newest Alpine version that has
both images, and resolves both digests on that registry before editing anything.
A new .NET release, a newer Alpine version, or a rebuilt tag releases a new image
revision.

`wodby/odoo` builds on Odoo's official image, which publishes one series per
major version and dates its builds (`20.0-20261102`). Its updater takes the
newest dated tag of each series and resolves every digest before editing
anything. A new Odoo build or a rebuilt tag releases a new image revision.

`wodby/redmine` builds each Redmine release line on Redmine's official Debian
image (`7.0.3-trixie`). Its updater moves each line to its newest patch release
and resolves every digest before editing anything. A new patch release or a
rebuilt tag releases a new image revision. A new release line is reported for
manual review, because it also needs a new service option.

`wodby/senaite` builds SENAITE LIMS, a Python 2.7 application, on Ubuntu 22.04,
which still ships Python 2.7 with security updates. The table lists the Ubuntu
release because the image follows its base image, not a SENAITE line. A new
`ubuntu:22.04` digest is pinned and releases a new image revision, whose build
also installs Ubuntu's latest package updates. A new SENAITE release on PyPI is
reported for manual review, because it needs new package pins and a review of
the installed hotfix.

`wodby/discourse` publishes Discourse's monthly release and its extended support
release (ESR), each on a dated `discourse/base` web-only image (`-stable` for the
ESR). Its updater moves each line to its newest patch release and newest base
image, and resolves every digest before editing anything. A new patch release,
a newer base image or a rebuilt tag releases a new image revision. A new monthly
line is reported for manual review, because it also needs a new service option.
