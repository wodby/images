"""The vulnerability gate defers only fixes the image's repositories cannot install yet."""
import importlib.util
from pathlib import Path
import unittest

SPEC = importlib.util.spec_from_file_location('grype_gate', Path(__file__).parents[1] / 'scripts/grype_gate.py')
grype_gate = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(grype_gate)

APK_POLICY = """busybox policy:
  1.38.0-r9:
    lib/apk/db/installed
    https://cdn.alpinelinux.org/v3.25/main
  1.38.0-r13:
    https://cdn.alpinelinux.org/v3.25/main
ssl_client policy:
  1.38.0-r9:
    lib/apk/db/installed
    https://cdn.alpinelinux.org/v3.25/main
"""

DEB_POLICY = """libssl3t64:
  Installed: 3.5.9-1~deb13u1
  Candidate: 3.5.10-1~deb13u1
  Version table:
     3.5.10-1~deb13u1 500
        500 http://deb.debian.org/debian-security trixie-security/main arm64 Packages
 *** 3.5.9-1~deb13u1 500
        500 http://deb.debian.org/debian trixie/main arm64 Packages
        100 /var/lib/dpkg/status
libc6:
  Installed: 2.41-12
  Candidate: 2.41-12
  Version table:
 *** 2.41-12 500
        500 http://deb.debian.org/debian trixie/main arm64 Packages
        100 /var/lib/dpkg/status
"""


def match(name='busybox', version='1.38.0-r9', kind='apk', cve='CVE-2026-38753',
          severity='High', state='fixed', fixes=('1.38.0-r10',), rules=None):
    result = {'artifact': {'name': name, 'version': version, 'type': kind},
              'vulnerability': {'id': cve, 'severity': severity,
                                'fix': {'state': state, 'versions': list(fixes)}}}
    if rules is not None:
        result['appliedIgnoreRules'] = rules
    return result


class Repositories:
    """Answers from a fixed table; None simulates a package the image cannot list."""

    def __init__(self, offered=None, error=None):
        self.offered_fixes, self.error, self.calls = offered or {}, error, []

    def offered(self, kind, wanted):
        self.calls.append((kind, {name: set(fixes) for name, fixes in wanted.items()}))
        if self.error:
            raise RuntimeError(self.error)
        return {(name, fixed): self.offered_fixes.get((kind, name, fixed))
                for name, fixes in wanted.items() for fixed in fixes}


def run_gate(matches, repositories, ignored=(), only_fixed=True, cutoff='high'):
    return grype_gate.gate({'matches': list(matches), 'ignoredMatches': list(ignored)},
                           'docker:wodby/go:1.27-arm64', 'linux/arm64', cutoff, only_fixed,
                           repositories)


class ParserTests(unittest.TestCase):
    def test_apk_policy_lists_installed_and_repository_versions(self):
        self.assertEqual(grype_gate.parse_apk_policy(APK_POLICY),
                         {'busybox': ['1.38.0-r9', '1.38.0-r13'], 'ssl_client': ['1.38.0-r9']})

    def test_apt_policy_reads_only_the_version_table(self):
        self.assertEqual(grype_gate.parse_deb_policy(DEB_POLICY),
                         {'libssl3t64': ['3.5.10-1~deb13u1', '3.5.9-1~deb13u1'],
                          'libc6': ['2.41-12']})

    def test_only_container_sources_can_be_probed(self):
        self.assertEqual(grype_gate.container_image('docker:wodby/go:1.27-arm64'), 'wodby/go:1.27-arm64')
        self.assertEqual(grype_gate.container_image('registry:docker.io/wodby/go:1.27'), 'docker.io/wodby/go:1.27')
        self.assertEqual(grype_gate.container_image('wodby/go:1.27'), 'wodby/go:1.27')
        self.assertIsNone(grype_gate.container_image('docker-archive:/tmp/image.tar'))
        self.assertIsNone(grype_gate.container_image('dir:/src'))


class GateTests(unittest.TestCase):
    def test_fix_missing_from_the_image_repositories_is_deferred(self):
        repositories = Repositories({('apk', 'busybox', '1.38.0-r10'): False})
        code, text, summary, annotations = run_gate([match()], repositories)
        self.assertEqual(code, 0)
        self.assertIn('deferred', text)
        self.assertEqual([level for level, _ in annotations], ['warning'])
        self.assertIn('CVE-2026-38753 in busybox 1.38.0-r9', annotations[0][1])
        self.assertEqual(repositories.calls, [('apk', {'busybox': {'1.38.0-r10'}})])

    def test_fix_the_image_could_install_fails(self):
        code, _, _, annotations = run_gate(
            [match()], Repositories({('apk', 'busybox', '1.38.0-r10'): True}))
        self.assertEqual(code, 1)
        self.assertEqual(annotations[-1][0], 'error')

    def test_unknown_availability_fails_closed(self):
        self.assertEqual(run_gate([match()], Repositories({}))[0], 1)

    def test_probe_errors_fail_closed_and_are_reported(self):
        code, text, _, _ = run_gate([match()], Repositories(error='no shell'))
        self.assertEqual(code, 1)
        self.assertIn('Could not list apk repository versions in the image: no shell', text)

    def test_deferral_needs_every_listed_fix_version_to_be_missing(self):
        repositories = Repositories({('apk', 'busybox', '1.38.0-r10'): False,
                                     ('apk', 'busybox', '1.37.0-r40'): None})
        self.assertEqual(run_gate([match(fixes=('1.38.0-r10', '1.37.0-r40'))], repositories)[0], 1)

    def test_language_packages_and_binaries_are_never_deferred(self):
        repositories = Repositories()
        for kind in ('go-module', 'npm', 'binary'):
            self.assertEqual(run_gate([match(name='stdlib', kind=kind, fixes=('1.27.6',))],
                                      repositories)[0], 1)
        self.assertEqual(repositories.calls, [])

    def test_one_deferred_finding_does_not_hide_another_failure(self):
        repositories = Repositories({('apk', 'busybox', '1.38.0-r10'): False,
                                     ('apk', 'sqlite-libs', '3.54.1-r1'): True})
        code, text, _, _ = run_gate(
            [match(), match(name='sqlite-libs', version='3.54.1-r0', cve='CVE-2026-1', fixes=('3.54.1-r1',))],
            repositories)
        self.assertEqual(code, 1)
        self.assertIn('1 vulnerabilities', text)
        self.assertIn('1 are deferred', text)

    def test_findings_below_the_cutoff_or_without_a_fix_are_out_of_scope(self):
        repositories = Repositories()
        matches = [match(severity='Medium'), match(state='not-fixed', fixes=())]
        self.assertEqual(run_gate(matches, repositories)[0], 0)
        self.assertEqual(repositories.calls, [])

    def test_unfixed_findings_fail_when_the_gate_includes_them(self):
        self.assertEqual(run_gate([match(state='not-fixed', fixes=())], Repositories(),
                                  only_fixed=False)[0], 1)

    def test_critical_counts_at_a_high_cutoff(self):
        repositories = Repositories({('apk', 'busybox', '1.38.0-r10'): True})
        self.assertEqual(run_gate([match(severity='Critical')], repositories)[0], 1)

    def test_ignored_findings_stay_visible_with_their_reason(self):
        ignored = [match(rules=[{'vulnerability': 'CVE-2026-38753', 'reason': 'arm64 mirror lag'}])]
        code, text, summary, _ = run_gate([], Repositories(), ignored=ignored)
        self.assertEqual(code, 0)
        self.assertIn('ignored: arm64 mirror lag', text)
        self.assertIn('| High | CVE-2026-38753 | busybox |', summary)

    def test_missing_matches_is_an_error(self):
        with self.assertRaises(ValueError):
            grype_gate.gate({}, 'docker:x', '', 'high', True, Repositories())


if __name__ == '__main__':
    unittest.main()
