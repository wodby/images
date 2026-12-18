#!/usr/bin/env python3
"""Nightly vulnerability report for the published catalog images.

Image builds do not gate on vulnerabilities: a nightly rebuild is itself the
remediation, and blocking it keeps the fixes it carries from being published.
This report scans what users actually pull instead, once the nightly rebuilds
have finished, and points out only what we can act on.

  plan    List the floating Docker Hub tags of every catalog image (one target
          per image digest) and split them into shards.
  scan    Scan one shard for one architecture with Grype and classify each
          high or critical finding that has a fix.
  report  Merge the shard results, compare them with the previous report,
          render text, Markdown and HTML, and send an email when something new
          needs action.

Finding categories:

  rebuild    An OS package (apk or deb) whose fixed version the image's own
             repositories offer for that architecture, but the published image
             does not have. A rebuild should pick it up; if one already ran,
             something pins the package or the build is failing.
  component  A language package or bundled binary with a fixed version: npm's
             bundled tar, the Go runtime inside a downloaded binary, and so on.
             It needs a newer upstream release, or a change in how we build or
             download that component.
  waiting    An OS package whose fixed version the image's repositories do not
             offer yet, such as Alpine's aarch64 repositories lagging x86_64.
             Nothing to do; it moves to "rebuild" once the fix is published.
  unchecked  An OS package finding whose repositories could not be queried.

Findings without a fix or below the severity cutoff are only counted. No
exceptions are applied: the report never blocks anything.
"""

import argparse
from collections import defaultdict
from datetime import datetime, timedelta, timezone
import html
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time
from typing import Any, Callable
import urllib.error
import urllib.request

SCRIPTS = Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPTS))

ARCHES = ('amd64', 'arm64')
SEVERITIES = ('unknown', 'negligible', 'low', 'medium', 'high', 'critical')
OS_PACKAGE_TYPES = ('apk', 'deb')
CATEGORIES = ('rebuild', 'component', 'waiting', 'unchecked')
# Categories that ask for action; only new ones of these trigger an email.
ACTIONABLE = ('rebuild', 'component')
HUB = 'https://hub.docker.com/v2'
USER_AGENT = 'wodby-images-vulnerability-report/1.0'

# Tags that are not what users pull as a moving image: per-architecture and
# per-build tags, immutable revision aliases (-r12), exact versions such as
# 1.27.5 or the older 1.27-0.1.11 release tags, and macOS development variants,
# which differ from -dev only in the user ID.
SKIPPED_TAG = re.compile(r'-(amd64|arm64)$|-build-|(^|-)r\d+($|-)|(^|-)\d+\.\d+\.\d+($|-)|macos')


# --- plan ---------------------------------------------------------------------

class Hub:
    """Docker Hub API client with optional login and retries on rate limits."""

    def __init__(self, username='', password='', sleep=time.sleep):
        self.token, self.sleep, self.warnings = None, sleep, []
        if username and password:
            try:
                self.token = self.login(username, password)
            except (OSError, ValueError, KeyError) as error:
                # Listing public tags works without a login, only with lower rate limits.
                self.warnings.append(f'Docker Hub login failed, listing tags anonymously: {error}')

    @staticmethod
    def login(username, secret):
        """Exchange a password, personal or organization access token for an API token.

        /auth/token accepts personal and organization access tokens; the older
        /users/login endpoint is kept as a fallback for account passwords.
        """
        attempts = (('auth/token', {'identifier': username, 'secret': secret}, 'access_token'),
                    ('users/login', {'username': username, 'password': secret}, 'token'))
        for number, (path, body, field) in enumerate(attempts):
            request = urllib.request.Request(f'{HUB}/{path}', data=json.dumps(body).encode(), method='POST',
                                             headers={'Content-Type': 'application/json', 'User-Agent': USER_AGENT})
            try:
                with urllib.request.urlopen(request, timeout=30) as response:
                    return json.load(response)[field]
            except urllib.error.HTTPError as error:
                if error.code not in (400, 401, 403) or number == len(attempts) - 1:
                    raise

    def get(self, url):
        attempt = 0
        while True:
            headers = {'User-Agent': USER_AGENT}
            if self.token:
                headers['Authorization'] = f'Bearer {self.token}'
            try:
                with urllib.request.urlopen(urllib.request.Request(url, headers=headers), timeout=30) as response:
                    return json.load(response)
            except urllib.error.HTTPError as error:
                if error.code == 404:
                    return None
                if error.code == 403 and self.token:
                    # Docker Hub accepts some tokens at login, such as organization access
                    # tokens, but refuses them here. Public tags list without one.
                    self.token = None
                    self.warnings.append('Docker Hub refused the access token for listing tags, '
                                         'listing tags anonymously')
                    continue
                # Docker Hub answers rate-limited API calls with 429 or 403.
                if error.code not in (403, 429) or attempt == 5:
                    raise
                self.sleep(int(error.headers.get('Retry-After') or 0) or 15 * (attempt + 1))
                attempt += 1

    def tags(self, image, since):
        """Yield tags updated since the cutoff, newest first."""
        url = f'{HUB}/repositories/{image}/tags?page_size=100&ordering=last_updated'
        while url:
            page = self.get(url)
            if not page:
                return
            for tag in page.get('results') or []:
                if (tag.get('last_updated') or '') < since:
                    return
                yield tag
            url = page.get('next')


def select_targets(image, tags):
    """One target per image digest, with the floating tags that point to it."""
    targets = {}
    for tag in tags:
        digest = tag.get('digest')
        if not digest or SKIPPED_TAG.search(tag['name']):
            continue
        arches = {i.get('architecture') for i in tag.get('images') or []
                  if i.get('os') == 'linux' and i.get('architecture') in ARCHES}
        target = targets.setdefault(digest, {'image': image, 'digest': digest, 'tags': [], 'arches': set(),
                                             'updated': ''})
        target['tags'].append(tag['name'])
        target['arches'] |= arches
        target['updated'] = max(target['updated'], (tag.get('last_updated') or '')[:10])
    result = []
    for target in targets.values():
        if not target['arches']:
            continue
        result.append({**target, 'tags': sorted(target['tags'], key=tag_order),
                       'arches': sorted(target['arches'])})
    return sorted(result, key=lambda t: (t['image'], tag_order(t['tags'][0])))


def tag_order(tag):
    """Shorter, more general tags first: latest, 1, 1.27, 1.27-dev."""
    return (tag != 'latest', len(tag), tag)


def shard_targets(targets, shards):
    """Spread each architecture's targets round-robin over the shards."""
    assignments = {}
    for arch in ARCHES:
        index = 0
        for target in targets:
            if arch in target['arches']:
                assignments[(target['image'], target['digest'], arch)] = index % shards
                index += 1
    return assignments


def catalog(readme):
    """Catalog images and their repository refs, as the update report reads them."""
    import image_update_report
    refs = {}
    for item in image_update_report.parse_readme(Path(readme)):
        refs.setdefault(item.image, item.ref)
    return refs


def plan(args):
    import image_update_report
    refs = catalog(args.readme)
    if args.images:
        wanted = set(args.images.split(','))
        refs = {image: ref for image, ref in refs.items() if image in wanted}
    hub = Hub(os.environ.get('DOCKERHUB_USERNAME', ''), os.environ.get('DOCKERHUB_TOKEN', ''))
    since = (datetime.now(timezone.utc) - timedelta(days=args.days)).isoformat()
    targets, warnings, unlisted = [], [], 0
    for image, ref in sorted(refs.items()):
        try:
            found = select_targets(image, hub.tags(image, since))
        except (OSError, ValueError) as error:
            warnings.append(f'Could not list Docker Hub tags of `{image}`: {error}')
            unlisted += 1
            continue
        if not found:
            warnings.append(f'`{image}` has no floating tags updated in the last {args.days} days')
        targets.extend(found)
    # Hub warnings come first; the Hub can add one while listing tags.
    warnings = hub.warnings + warnings
    assignments = shard_targets(targets, args.shards)
    for target in targets:
        target['shards'] = {arch: assignments[(target['image'], target['digest'], arch)]
                            for arch in target['arches']}
    result = {'generated_at': datetime.now(timezone.utc).isoformat(), 'days': args.days,
              'shards': args.shards, 'targets': targets, 'warnings': warnings}
    Path(args.output).write_text(json.dumps(result, indent=2) + '\n')
    matrix = {'include': [{'arch': arch, 'shard': shard,
                           'runner': 'ubuntu-24.04-arm' if arch == 'arm64' else 'ubuntu-24.04'}
                          for arch in ARCHES for shard in range(args.shards)
                          if any(t['shards'].get(arch) == shard for t in targets)]}
    print(f'{len(targets)} image digests from {len(refs)} catalog images; '
          f'{sum(len(t["arches"]) for t in targets)} scans in {len(matrix["include"])} jobs')
    for warning in warnings:
        print(f'::warning::{warning}')
    if os.environ.get('GITHUB_OUTPUT'):
        with open(os.environ['GITHUB_OUTPUT'], 'a') as handle:
            handle.write(f'matrix={json.dumps(matrix)}\n')
    if refs and unlisted == len(refs):
        # Nothing could be listed, so a report would look clean while covering nothing.
        print('::error::Could not list the tags of any catalog image')
        return 1
    return 0


# --- scan ---------------------------------------------------------------------

# Each script receives package names and prints the package manager's policy
# listing for them; it refreshes the index without keeping a cache.
POLICY_SCRIPTS = {
    'apk': 'apk -U --no-cache policy "$@"',
    'deb': 'apt-get update -qq >/dev/null && apt-cache policy "$@"',
}

# Each script receives "available fixed" version pairs and prints, per pair,
# "<available> <fixed> yes" when the available version is the fixed one or
# newer, otherwise "no", using the package manager's own version ordering.
COMPARE_SCRIPTS = {
    'apk': ('while [ "$#" -gt 1 ]; do r=$(apk version -t "$1" "$2"); '
            'case "$r" in ">"|"=") a=yes;; "<") a=no;; *) a=error;; esac; '
            'echo "$1 $2 $a"; shift 2; done'),
    'deb': ('while [ "$#" -gt 1 ]; do if dpkg --compare-versions "$1" ge "$2"; '
            'then a=yes; else a=no; fi; echo "$1 $2 $a"; shift 2; done'),
}


def parse_apk_policy(output):
    """Map each package in `apk policy` output to the versions listed for it."""
    versions, package = {}, None
    for line in output.splitlines():
        header = re.fullmatch(r'(\S+) policy:', line)
        if header:
            package = header.group(1)
            versions[package] = []
            continue
        version = re.fullmatch(r'  (\S+):', line)
        if package and version:
            versions[package].append(version.group(1))
    return versions


def parse_deb_policy(output):
    """Map each package in `apt-cache policy` output to its version table."""
    versions, package, table = {}, None, False
    for line in output.splitlines():
        header = re.fullmatch(r'(\S+):', line)
        if header:
            package, table = header.group(1), False
            versions[package] = []
            continue
        if package and line.strip() == 'Version table:':
            table = True
            continue
        # " *** <version> <priority>" marks the installed version; other
        # versions have five spaces before them, their sources more.
        version = re.fullmatch(r' (?:\*\*\*| {3}) (\S+) -?\d+', line)
        if package and table and version:
            versions[package].append(version.group(1))
    return versions


PARSERS = {'apk': parse_apk_policy, 'deb': parse_deb_policy}


class ImageRepositories:
    """Ask a published image's package manager which versions its repositories offer.

    The image runs for its own platform on a runner of that architecture, so
    the answer comes from exactly the repositories and architecture it builds
    from.
    """

    def __init__(self, reference, platform):
        self.reference, self.platform = reference, platform

    def run(self, script, args):
        command = ['docker', 'run', '--rm', '--pull', 'missing', '--platform', self.platform,
                   '--user', '0', '--entrypoint', 'sh', self.reference, '-c', script, 'sh', *args]
        result = subprocess.run(command, text=True, capture_output=True, timeout=600)
        if result.returncode:
            raise RuntimeError((result.stderr.strip() or f'exit code {result.returncode}').splitlines()[-1])
        return result.stdout

    def offered(self, kind, wanted):
        """Map (package, fixed version) to True, False, or None when unknown.

        `wanted` maps each package to the fix versions the database lists. A fix
        is offered when any listed version is one of them or newer.
        """
        packages = sorted(wanted)
        available = PARSERS[kind](self.run(POLICY_SCRIPTS[kind], packages))
        pairs = sorted({(a, f) for p in packages for a in available.get(p, []) for f in wanted[p]})
        answers = {}
        if pairs:
            for line in self.run(COMPARE_SCRIPTS[kind], [v for pair in pairs for v in pair]).splitlines():
                parts = line.split()
                if len(parts) == 3 and parts[2] in ('yes', 'no'):
                    answers[(parts[0], parts[1])] = parts[2] == 'yes'
        result = {}
        for package in packages:
            for fixed in wanted[package]:
                checks = [answers.get((a, fixed)) for a in available.get(package) or []]
                if any(checks):
                    result[(package, fixed)] = True
                elif checks and all(c is False for c in checks):
                    result[(package, fixed)] = False
                else:
                    result[(package, fixed)] = None
        return result


def severity_rank(name):
    """Unknown or unrecognised severities rank lowest, as Grype ranks them."""
    name = (name or 'unknown').lower()
    return SEVERITIES.index(name) if name in SEVERITIES else 0


def fix_versions(match):
    return [v for v in match['vulnerability'].get('fix', {}).get('versions') or [] if v]


def finding(match, category):
    artifact, vulnerability = match['artifact'], match['vulnerability']
    return {'category': category, 'id': vulnerability['id'],
            'severity': vulnerability.get('severity') or 'Unknown',
            'package': artifact['name'], 'version': artifact.get('version', ''),
            'type': artifact.get('type', ''), 'fixed': fix_versions(match),
            'locations': sorted({loc.get('path') for loc in artifact.get('locations') or []
                                 if loc.get('path')})[:3]}


def classify(report, repositories, cutoff='high'):
    """Classify one Grype report; never raise on package manager errors."""
    if not isinstance(report.get('matches'), list):
        raise ValueError('Missing Grype matches')
    fixed, unfixed = [], 0
    for match in report['matches']:
        if severity_rank(match['vulnerability'].get('severity')) < severity_rank(cutoff):
            continue
        if match['vulnerability'].get('fix', {}).get('state') == 'fixed' and fix_versions(match):
            fixed.append(match)
        else:
            unfixed += 1
    wanted, notes = {}, []
    for match in fixed:
        kind = match['artifact'].get('type')
        if kind in OS_PACKAGE_TYPES:
            wanted.setdefault(kind, {}).setdefault(match['artifact']['name'], set()).update(fix_versions(match))
    offered = {}
    for kind, packages in wanted.items():
        try:
            for (name, version), answer in repositories.offered(kind, packages).items():
                offered[(kind, name, version)] = answer
        except (RuntimeError, OSError, subprocess.SubprocessError) as error:
            notes.append(f'Could not list {kind} repository versions: {error}')
    findings = []
    for match in fixed:
        kind, name = match['artifact'].get('type'), match['artifact']['name']
        if kind not in OS_PACKAGE_TYPES:
            findings.append(finding(match, 'component'))
            continue
        answers = [offered.get((kind, name, v)) for v in fix_versions(match)]
        if any(answers):
            findings.append(finding(match, 'rebuild'))
        elif all(a is False for a in answers):
            findings.append(finding(match, 'waiting'))
        else:
            findings.append(finding(match, 'unchecked'))
    distro = report.get('distro') or {}
    return {'distro': ' '.join(filter(None, [distro.get('name'), distro.get('version')])),
            'findings': findings, 'unfixed': unfixed, 'notes': notes}


def scan_target(target, arch, grype, cutoff, run=subprocess.run, repositories=ImageRepositories):
    reference = f'{target["image"]}@{target["digest"]}'
    platform = f'linux/{arch}'
    base = {'image': target['image'], 'digest': target['digest'], 'tags': target['tags'], 'arch': arch,
            'updated': target.get('updated', '')}
    with tempfile.TemporaryDirectory() as directory:
        output = Path(directory) / 'grype.json'
        command = [grype, f'registry:{reference}', '--platform', platform, '--by-cve',
                   '--output', f'json={output}', '--quiet']
        env = {**os.environ, 'GRYPE_SEARCH_SCOPE': 'squashed', 'GRYPE_DB_AUTO_UPDATE': 'false',
               'GRYPE_CHECK_FOR_APP_UPDATE': 'false'}
        result = run(command, text=True, capture_output=True, env=env, timeout=1200)
        if result.returncode:
            return {**base, 'error': (result.stderr.strip() or f'grype exit code {result.returncode}')[-500:]}
        report = json.loads(output.read_text())
    return {**base, **classify(report, repositories(reference, platform), cutoff)}


def scan(args):
    plan_data = json.loads(Path(args.plan).read_text())
    targets = [t for t in plan_data['targets'] if t.get('shards', {}).get(args.arch) == args.shard]
    results = []
    for number, target in enumerate(targets, 1):
        started = time.monotonic()
        try:
            result = scan_target(target, args.arch, args.grype, args.severity_cutoff)
        except (OSError, ValueError, subprocess.SubprocessError) as error:
            result = {'image': target['image'], 'digest': target['digest'], 'tags': target['tags'],
                      'arch': args.arch, 'error': str(error)[-500:]}
        finally:
            # Keep the runner's disk free; the probe pulls each image it checks.
            subprocess.run(['docker', 'image', 'rm', '-f', f'{target["image"]}@{target["digest"]}'],
                           capture_output=True)
        results.append(result)
        counts = defaultdict(int)
        for item in result.get('findings', []):
            counts[item['category']] += 1
        status = result.get('error') or ', '.join(f'{k} {v}' for k, v in sorted(counts.items())) or 'clean'
        print(f'[{number}/{len(targets)}] {target["image"]}:{target["tags"][0]} {args.arch} '
              f'({time.monotonic() - started:.0f}s): {status}', flush=True)
    Path(args.output).write_text(json.dumps({'arch': args.arch, 'shard': args.shard,
                                             'results': results}, indent=2) + '\n')
    return 0


# --- report -------------------------------------------------------------------

def finding_key(category, image, arch, item):
    """Identity used to tell new findings from ones already reported.

    Rebuild findings belong to one image and architecture. Component findings
    are grouped across images, so their identity is the component version and
    vulnerability.
    """
    if category == 'component':
        return '|'.join([category, item['type'], item['package'], item['version'], item['id']])
    return '|'.join([category, image, arch, item['package'], item['version'], item['id']])


def merge(results, previous_keys=None):
    """Group shard results into report sections and mark new actionable findings."""
    sections = {category: {} for category in CATEGORIES}
    errors, notes, keys = [], [], set()
    totals = defaultdict(int)
    for result in results:
        label = f'{result["image"]}:{result["tags"][0]}'
        if result.get('error'):
            errors.append({'image': result['image'], 'tags': result['tags'], 'arch': result['arch'],
                           'error': result['error']})
            continue
        totals['scans'] += 1
        totals['unfixed'] += result.get('unfixed', 0)
        for note in result.get('notes') or []:
            notes.append(f'{label} ({result["arch"]}): {note}')
        for item in result.get('findings') or []:
            category = item['category']
            totals[category] += 1
            key = finding_key(category, result['image'], result['arch'], item)
            if category in ACTIONABLE:
                keys.add(key)
            if category == 'component':
                group = sections[category].setdefault(
                    '|'.join([item['type'], item['package'], item['version']]),
                    {'package': item['package'], 'version': item['version'], 'type': item['type'],
                     'ids': set(), 'fixed': set(), 'locations': set(), 'images': set(), 'new': False})
                group['images'].add(f'{label} ({result["arch"]})')
            elif category == 'waiting':
                # Binary packages built from one source (busybox, busybox-binsh,
                # ssl_client) share the version and the fix: list them together.
                group = sections[category].setdefault(
                    '|'.join([result['arch'], result.get('distro', ''), item['version'], item['id']]),
                    {'packages': set(), 'version': item['version'], 'arch': result['arch'],
                     'distro': result.get('distro', ''), 'ids': set(), 'fixed': set(),
                     'locations': set(), 'images': set(), 'new': False})
                group['packages'].add(item['package'])
                group['images'].add(label)
            else:
                group = sections[category].setdefault(
                    '|'.join([result['image'], result['digest'], result['arch']]),
                    {'image': result['image'], 'tags': result['tags'], 'arch': result['arch'],
                     'updated': result.get('updated', ''), 'distro': result.get('distro', ''),
                     'packages': {}, 'new': False})
                package = group['packages'].setdefault(
                    item['package'], {'version': item['version'], 'ids': set(), 'fixed': set()})
                package['ids'].add(item['id'])
                package['fixed'].update(item['fixed'])
                if previous_keys is not None and category in ACTIONABLE and key not in previous_keys:
                    group['new'] = True
                continue
            group['ids'].add(item['id'])
            group['fixed'].update(item['fixed'])
            group['locations'].update(item['locations'])
            if previous_keys is not None and category in ACTIONABLE and key not in previous_keys:
                group['new'] = True
    if previous_keys is None:
        for category in ACTIONABLE:
            for group in sections[category].values():
                group['new'] = True
    return {'sections': {c: [plain(g) for _, g in sorted(sections[c].items())] for c in CATEGORIES},
            'errors': errors, 'notes': notes, 'totals': dict(totals), 'keys': sorted(keys),
            'compared': previous_keys is not None}


def plain(value):
    """Sets to sorted lists, so the report is stable JSON."""
    if isinstance(value, set):
        return sorted(value)
    if isinstance(value, dict):
        return {k: plain(v) for k, v in value.items()}
    if isinstance(value, list):
        return [plain(v) for v in value]
    return value


def new_actionable(report):
    return sum(1 for c in ACTIONABLE for g in report['sections'][c] if g['new'])


def short(values, limit=6):
    values = list(values)
    return ', '.join(values[:limit]) + (f' and {len(values) - limit} more' if len(values) > limit else '')


def plural(count, word):
    return f'{count} {word}' + ('' if count == 1 else 's')


def rebuild_line(group, today):
    """One image and architecture, with the packages its repositories have fixes for."""
    packages = sorted(group['packages'].items())
    cves = {cve for _, package in packages for cve in package['ids']}
    text = f'`{group["image"]}:{group["tags"][0]}` {group["arch"]}'
    if len(group['tags']) > 1:
        text += f' (also {short(group["tags"][1:], 4)})'
    if group.get('updated'):
        text += f', published {group["updated"]}'
        age = (today - datetime.fromisoformat(group['updated']).date()).days
        if age > 14:
            # An image nobody rebuilds may be an end-of-life line.
            text += f', not rebuilt for {age} days'
    return (text + f': {plural(len(packages), "package")} ({plural(len(cves), "CVE")}): '
            + short([f'`{name}` {package["version"]}' for name, package in packages], 8))


def lines_for(report, today=None):
    """(title, intro, [(new, text)]) per section, shared by every format."""
    today = today or datetime.now(timezone.utc).date()
    sections = report['sections']
    blocks = []
    rebuild = [(g['new'], rebuild_line(g, today)) for g in
               sorted(sections['rebuild'], key=lambda g: (g.get('updated') or ''), reverse=True)]
    blocks.append(('Fixed packages the published image lacks', 'The repositories these images install '
                   'from already offer the fixed package. A rebuild should pick it up; if one already ran, '
                   'check whether the build is failing or something pins the package.', rebuild))
    component = [(g['new'], f'`{g["package"]}` {g["version"]} ({g["type"]}) → {short(g["fixed"], 2)}: '
                  f'{short(g["ids"], 4)}. In {short(g["images"], 4)}'
                  + (f'. Path: `{g["locations"][0]}`' if g['locations'] else ''))
                 for g in sections['component']]
    blocks.append(('Bundled components with a fixed version', 'Language packages and binaries that come '
                   'from an upstream release or from how we build or download them. Update the component '
                   'if we ship it ourselves; otherwise it waits for upstream.', component))
    waiting = [(False, f'{", ".join(f"`{p}`" for p in g["packages"])} {g["version"]} on {g["distro"]} '
                f'{g["arch"]} → {short(g["fixed"], 2)} ({short(g["ids"], 3)}): {plural(len(g["images"]), "image")}')
               for g in sections['waiting']]
    blocks.append(('Waiting for distribution packages', 'Fixed upstream, but the repositories these images '
                   'install from do not offer the fixed package yet. Nothing to do.', waiting))
    unchecked = [(False, f'`{g["image"]}:{g["tags"][0]}` {g["arch"]}: '
                  + ', '.join(f'`{n}` {p["version"]}' for n, p in sorted(g['packages'].items())))
                 for g in sections['unchecked']]
    unchecked += [(False, note) for note in report['notes']]
    unchecked += [(False, f'`{e["image"]}:{e["tags"][0]}` {e["arch"]}: scan failed: {e["error"]}')
                  for e in report['errors']]
    blocks.append(('Could not check', 'Scans or package lookups that failed.', unchecked))
    return blocks


def summary_line(report):
    totals = report['totals']
    sections = report['sections']
    line = (f'{plural(totals.get("scans", 0), "image scan")}. '
            f'Images missing fixes their repositories offer: {len(sections["rebuild"])}. '
            f'Bundled components with a fixed version: {len(sections["component"])}. '
            f'Findings waiting for distribution packages: {totals.get("waiting", 0)}. '
            f'Failed scans: {len(report["errors"])}.')
    if report['compared']:
        line += f' {plural(new_actionable(report), "actionable item")} new since the previous report.'
    else:
        line += ' No previous report to compare with, so every actionable item counts as new.'
    return line + f' Not listed: {totals.get("unfixed", 0)} high or critical findings without a fix.'


def render_markdown(report, run_url=''):
    out = ['# Image vulnerability report', '', summary_line(report)]
    if run_url:
        out += ['', f'Run: {run_url}']
    for title, intro, items in lines_for(report):
        if not items:
            continue
        out += ['', f'## {title}', '', intro, '']
        out += [f'- {"**New:** " if new else ""}{text}' for new, text in items]
    return '\n'.join(out) + '\n'


def render_text(report, run_url=''):
    return render_markdown(report, run_url).replace('**New:** ', 'NEW: ').replace('`', '')


def render_html(report, run_url=''):
    import image_report_email
    parts = ['<div style="font-family:-apple-system,Segoe UI,Helvetica,Arial,sans-serif;'
             'font-size:14px;line-height:1.5;color:#111827;">',
             '<h1 style="font-size:20px;margin:0 0 12px 0;">Image vulnerability report</h1>',
             f'<p>{html.escape(summary_line(report))}</p>']
    if run_url:
        parts.append(f'<p><a href="{html.escape(run_url)}">Workflow run</a></p>')
    for title, intro, items in lines_for(report):
        if not items:
            continue
        rows = ''.join('<li>' + ('<strong>New:</strong> ' if new else '')
                       + image_report_email.html_inline_markdown(text) + '</li>' for new, text in items)
        parts.append(f'<h2 style="margin:24px 0 6px 0;font-size:18px;">{html.escape(title)}</h2>'
                     f'<p style="margin:0;color:#4b5563;">{image_report_email.html_inline_markdown(intro)}</p>'
                     f'<ul style="margin:8px 0 0 20px;padding:0;">{rows}</ul>')
    parts.append('</div>')
    return ''.join(parts)


def load_results(directory):
    results = []
    for path in sorted(Path(directory).rglob('*.json')):
        data = json.loads(path.read_text())
        if isinstance(data.get('results'), list):
            results.extend(data['results'])
    return results


def load_previous_keys(path):
    if not path or not Path(path).is_file():
        return None
    return set(json.loads(Path(path).read_text()).get('keys') or [])


def expected_scans(plan_path):
    if not plan_path or not Path(plan_path).is_file():
        return None
    return sum(len(t['arches']) for t in json.loads(Path(plan_path).read_text())['targets'])


def report_command(args):
    results = load_results(args.results)
    report = merge(results, load_previous_keys(args.previous))
    plan_data = json.loads(Path(args.plan).read_text()) if args.plan and Path(args.plan).is_file() else {}
    for warning in plan_data.get('warnings') or []:
        report['notes'].append(warning)
    expected = expected_scans(args.plan)
    if expected is not None and len(results) < expected:
        report['notes'].append(f'{expected - len(results)} of {expected} planned scans returned no result; '
                               'a scan job failed or timed out.')
    out = Path(args.output_dir)
    out.mkdir(parents=True, exist_ok=True)
    (out / 'image-vulnerability-report.json').write_text(json.dumps(report, indent=2) + '\n')
    markdown = render_markdown(report, args.run_url)
    (out / 'image-vulnerability-report.md').write_text(markdown)
    print(markdown)
    if os.environ.get('GITHUB_STEP_SUMMARY'):
        with open(os.environ['GITHUB_STEP_SUMMARY'], 'a') as handle:
            handle.write(markdown)
    new = new_actionable(report)
    if args.send_email:
        if new:
            import image_report_email
            subject = f'[wodby/images] Image vulnerabilities: {new} new actionable'
            image_report_email.send_email(subject, render_text(report, args.run_url),
                                          render_html(report, args.run_url))
        else:
            print('No new actionable findings; no email sent.')
    return 0


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split('\n\n')[0])
    commands = parser.add_subparsers(dest='command', required=True)
    p = commands.add_parser('plan', help='List scan targets and shards')
    p.add_argument('--readme', default='README.md')
    p.add_argument('--output', default='plan.json')
    p.add_argument('--shards', type=int, default=8)
    p.add_argument('--days', type=int, default=60, help='Skip tags not updated for this many days')
    p.add_argument('--images', default='', help='Comma-separated catalog images to limit the plan to')
    s = commands.add_parser('scan', help='Scan one shard for one architecture')
    s.add_argument('--plan', default='plan.json')
    s.add_argument('--arch', required=True, choices=ARCHES)
    s.add_argument('--shard', type=int, required=True)
    s.add_argument('--grype', default='grype')
    s.add_argument('--severity-cutoff', default='high', choices=SEVERITIES[1:])
    s.add_argument('--output', required=True)
    r = commands.add_parser('report', help='Merge shard results and render the report')
    r.add_argument('--results', required=True, help='Directory with shard result JSON files')
    r.add_argument('--plan', default='')
    r.add_argument('--previous', default='', help='Previous image-vulnerability-report.json')
    r.add_argument('--output-dir', default='image-vulnerability-report')
    r.add_argument('--run-url', default='')
    r.add_argument('--send-email', action='store_true')
    args = parser.parse_args(argv)
    return {'plan': plan, 'scan': scan, 'report': report_command}[args.command](args)


if __name__ == '__main__':
    sys.exit(main())
