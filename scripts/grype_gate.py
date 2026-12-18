#!/usr/bin/env python3
"""Release gate over a Grype JSON report.

The gate rejects vulnerabilities at or above the severity cutoff. With
--only-fixed it rejects only those with a known fix, but a fix the vulnerability
database knows about is not always one the image can install: Alpine or Debian
may publish the advisory before the fixed package reaches the repository the
image uses, and one architecture's repository can lag behind another's.

For an OS package finding, the gate therefore asks the image's own package
manager, inside the built image and for its platform, which versions its
configured repositories offer. A finding whose fixed version is not offered yet
is deferred: reported as a warning instead of failing the build, and checked
again on every build, so it fails as soon as the fix becomes installable.
Anything the gate cannot check fails, as before.
"""

import argparse
import json
import os
import re
import subprocess
import sys

SEVERITIES = ('unknown', 'negligible', 'low', 'medium', 'high', 'critical')
# Package types whose repositories the gate can query from inside the image.
PACKAGE_MANAGERS = ('apk', 'deb')

# Each script receives package names as arguments and prints the package
# manager's policy listing; it refreshes the index without keeping a cache.
POLICY_SCRIPTS = {
    'apk': 'apk -U --no-cache policy "$@"',
    'deb': 'apt-get update -qq >/dev/null && apt-cache policy "$@"',
}

# Each script receives "available fixed" version pairs and prints one line per
# pair: "<available> <fixed> yes" when the available version is the fixed
# version or newer, otherwise "no".
COMPARE_SCRIPTS = {
    'apk': ('while [ "$#" -gt 1 ]; do r=$(apk version -t "$1" "$2"); '
            'case "$r" in ">"|"=") a=yes;; "<") a=no;; *) a=error;; esac; '
            'echo "$1 $2 $a"; shift 2; done'),
    'deb': ('while [ "$#" -gt 1 ]; do if dpkg --compare-versions "$1" ge "$2"; '
            'then a=yes; else a=no; fi; echo "$1 $2 $a"; shift 2; done'),
}


def severity_rank(name):
    """Unknown or unrecognised severities rank lowest, as Grype ranks them."""
    name = (name or 'unknown').lower()
    return SEVERITIES.index(name) if name in SEVERITIES else 0


def gated(match, cutoff, only_fixed):
    """Whether a match is in the gate's scope: severity and, optionally, fix state."""
    vulnerability = match['vulnerability']
    if severity_rank(vulnerability.get('severity')) < severity_rank(cutoff):
        return False
    return not only_fixed or vulnerability.get('fix', {}).get('state') == 'fixed'


def fix_versions(match):
    return [v for v in match['vulnerability'].get('fix', {}).get('versions') or [] if v]


def deferrable(match):
    """Only fixed OS package findings with known fix versions can be checked."""
    return (match['artifact'].get('type') in PACKAGE_MANAGERS
            and match['vulnerability'].get('fix', {}).get('state') == 'fixed'
            and bool(fix_versions(match)))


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
        # Version lines: " *** <version> <priority>" for the installed one, else
        # five spaces before the version; their sources are indented further.
        version = re.fullmatch(r' (?:\*\*\*| {3}) (\S+) -?\d+', line)
        if package and table and version:
            versions[package].append(version.group(1))
    return versions


PARSERS = {'apk': parse_apk_policy, 'deb': parse_deb_policy}


# Grype sources the gate cannot start a Docker container from.
UNSUPPORTED_SOURCES = ('docker-archive:', 'oci-archive:', 'oci-dir:', 'singularity:', 'dir:', 'file:',
                       'sbom:', 'podman:')


def container_image(image):
    """The Docker reference of a docker: or registry: Grype source, else None."""
    if image.startswith(UNSUPPORTED_SOURCES):
        return None
    for prefix in ('docker:', 'registry:'):
        if image.startswith(prefix):
            return image[len(prefix):]
    return image


class ImageRepositories:
    """Ask the image's package manager which versions its repositories offer."""

    def __init__(self, image, platform=''):
        self.image, self.platform = container_image(image), platform

    def run(self, script, args):
        command = ['docker', 'run', '--rm', '--user', '0', '--entrypoint', 'sh']
        if self.platform:
            command += ['--platform', self.platform]
        command += [self.image, '-c', script, 'sh', *args]
        result = subprocess.run(command, text=True, capture_output=True)
        if result.returncode:
            raise RuntimeError(result.stderr.strip() or f'exit code {result.returncode}')
        return result.stdout

    def offered(self, kind, wanted):
        """Map (package, fixed version) to True, False, or None when unknown.

        `wanted` maps each package to the fix versions the database lists. A fix
        is offered when any repository version is one of them or newer.
        """
        if not self.image:
            return {(p, f): None for p, fixes in wanted.items() for f in fixes}
        packages = sorted(wanted)
        available = PARSERS[kind](self.run(POLICY_SCRIPTS[kind], packages))
        pairs = sorted({(a, f) for p in packages for a in available.get(p, [])
                        for f in wanted[p]})
        answers = {}
        if pairs:
            for line in self.run(COMPARE_SCRIPTS[kind], [v for pair in pairs for v in pair]).splitlines():
                parts = line.split()
                if len(parts) == 3 and parts[2] in ('yes', 'no'):
                    answers[(parts[0], parts[1])] = parts[2] == 'yes'
        result = {}
        for package in packages:
            for fixed in wanted[package]:
                versions = available.get(package)
                if not versions:
                    result[(package, fixed)] = None
                    continue
                checks = [answers.get((a, fixed)) for a in versions]
                if any(checks):
                    result[(package, fixed)] = True
                elif all(c is False for c in checks):
                    result[(package, fixed)] = False
                else:
                    result[(package, fixed)] = None
        return result


def classify(matches, repositories):
    """Split gated matches into failures and deferrals; never raise on probe errors.

    A deferrable match is deferred only when every one of its fix versions is
    confirmed as not offered. A fix that is offered, or whose availability could
    not be confirmed, keeps the match failing.
    """
    wanted, notes = {}, []
    for match in matches:
        if deferrable(match):
            kind, name = match['artifact']['type'], match['artifact']['name']
            wanted.setdefault(kind, {}).setdefault(name, set()).update(fix_versions(match))
    offered = {}
    for kind, packages in wanted.items():
        try:
            for (name, fixed), answer in repositories.offered(kind, packages).items():
                offered[(kind, name, fixed)] = answer
        except (RuntimeError, OSError) as error:
            notes.append(f'Could not list {kind} repository versions in the image: {error}')
    failing, deferred = [], []
    for match in matches:
        if deferrable(match):
            kind, name = match['artifact']['type'], match['artifact']['name']
            answers = [offered.get((kind, name, f)) for f in fix_versions(match)]
            if answers and all(a is False for a in answers):
                deferred.append(match)
                continue
        failing.append(match)
    return failing, deferred, notes


def row(match, status):
    artifact, vulnerability = match['artifact'], match['vulnerability']
    return (vulnerability.get('severity', 'Unknown'), vulnerability['id'], artifact['name'],
            artifact.get('version', ''), artifact.get('type', ''),
            ', '.join(fix_versions(match)) or '-', status)


def ignore_reason(match):
    reasons = [r.get('reason') for r in match.get('appliedIgnoreRules') or [] if r.get('reason')]
    return 'ignored: ' + '; '.join(reasons) if reasons else 'ignored'


def table(rows):
    header = ('SEVERITY', 'VULNERABILITY', 'PACKAGE', 'INSTALLED', 'TYPE', 'FIXED IN', 'GATE')
    widths = [max(len(str(r[i])) for r in [header, *rows]) for i in range(len(header))]
    return '\n'.join('  '.join(str(v).ljust(w) for v, w in zip(r, widths)).rstrip()
                     for r in [header, *rows])


def markdown(rows):
    lines = ['| Severity | Vulnerability | Package | Installed | Type | Fixed in | Gate |',
             '| --- | --- | --- | --- | --- | --- | --- |']
    lines += ['| ' + ' | '.join(str(v).replace('|', '\\|') for v in r) + ' |' for r in rows]
    return '\n'.join(lines)


def gate(report, image, platform, cutoff, only_fixed, repositories=None):
    """Return (exit code, plain text, markdown summary, annotations)."""
    if not isinstance(report.get('matches'), list):
        raise ValueError('Missing Grype matches')
    matches = [m for m in report['matches'] if gated(m, cutoff, only_fixed)]
    ignored = [m for m in report.get('ignoredMatches') or [] if gated(m, cutoff, only_fixed)]
    failing, deferred, notes = classify(matches, repositories or ImageRepositories(image, platform))
    rows = ([row(m, 'fail') for m in failing]
            + [row(m, 'deferred: fix not in the image repositories yet') for m in deferred]
            + [row(m, ignore_reason(m)) for m in ignored])
    scope = f'{cutoff} or higher' + (' with a fix' if only_fixed else '')
    if failing:
        verdict = f'{len(failing)} vulnerabilities ({scope}) block the release.'
    else:
        verdict = f'No vulnerabilities ({scope}) block the release.'
    if deferred:
        verdict += (f' {len(deferred)} are deferred because their fixed packages are not in the'
                    ' repositories this image installs from yet; they fail once the fix is published.')
    text = '\n'.join([*notes, table(rows) if rows else '', verdict]).strip()
    summary = '\n\n'.join(filter(None, [f'### Vulnerability gate: `{image}`'
                                        + (f' ({platform})' if platform else ''),
                                        *notes, markdown(rows) if rows else '', verdict]))
    annotations = [('warning', f'{m["vulnerability"]["id"]} in {m["artifact"]["name"]} '
                    f'{m["artifact"].get("version", "")}: fixed in '
                    f'{", ".join(fix_versions(m))}, which is not in the image repositories yet')
                   for m in deferred]
    if failing:
        annotations.append(('error', verdict))
    return (1 if failing else 0), text, summary, annotations


def main():
    parser = argparse.ArgumentParser(description=__doc__.split('\n\n')[0])
    parser.add_argument('--report', required=True, help='Grype JSON report')
    parser.add_argument('--image', required=True, help='Scanned docker: or registry: source')
    parser.add_argument('--platform', default='')
    parser.add_argument('--severity-cutoff', default='high', choices=SEVERITIES[1:])
    parser.add_argument('--only-fixed', default='true', choices=('true', 'false'))
    args = parser.parse_args()
    with open(args.report) as handle:
        report = json.load(handle)
    code, text, summary, annotations = gate(report, args.image, args.platform,
                                            args.severity_cutoff, args.only_fixed == 'true')
    print(text)
    for level, message in annotations:
        print(f'::{level}::{message}')
    if os.environ.get('GITHUB_STEP_SUMMARY'):
        with open(os.environ['GITHUB_STEP_SUMMARY'], 'a') as handle:
            handle.write(summary + '\n')
    return code


if __name__ == '__main__':
    sys.exit(main())
