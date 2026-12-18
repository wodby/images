"""The nightly vulnerability report scans what users pull and reports only what needs action."""
import argparse
from contextlib import redirect_stdout
import importlib.util
import io
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch
import urllib.error

SCRIPTS = Path(__file__).parents[1] / 'scripts'
sys.path.insert(0, str(SCRIPTS))
SPEC = importlib.util.spec_from_file_location('image_vulnerabilities', SCRIPTS / 'image_vulnerabilities.py')
vuln = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(vuln)

APK_POLICY = """fetch https://dl-cdn.alpinelinux.org/alpine/v3.22/main/aarch64/APKINDEX.tar.gz
busybox policy:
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
"""


def tag(name, digest='sha256:a', arches=('amd64', 'arm64'), updated='2026-12-18T02:00:00Z'):
    return {'name': name, 'digest': digest, 'last_updated': updated,
            'images': [{'os': 'linux', 'architecture': a} for a in arches]}


def match(name='busybox', version='1.38.0-r9', kind='apk', cve='CVE-2026-38753', severity='High',
          state='fixed', fixes=('1.38.0-r10',), path='/lib/apk/db/installed'):
    return {'artifact': {'name': name, 'version': version, 'type': kind, 'locations': [{'path': path}]},
            'vulnerability': {'id': cve, 'severity': severity, 'fix': {'state': state, 'versions': list(fixes)}}}


class Repositories:
    """Answers from a fixed table; a missing entry is an unknown answer."""

    def __init__(self, offered=None, error=None):
        self.answers, self.error, self.calls = offered or {}, error, []

    def offered(self, kind, wanted):
        self.calls.append(kind)
        if self.error:
            raise RuntimeError(self.error)
        return {(name, fixed): self.answers.get((kind, name, fixed))
                for name, fixes in wanted.items() for fixed in fixes}


def result(image='wodby/go', tags=('latest', '1'), arch='arm64', findings=(), digest='sha256:a', **extra):
    return {'image': image, 'digest': digest, 'tags': list(tags), 'arch': arch, 'updated': '2026-12-18',
            'distro': 'alpine 3.25.1', 'findings': list(findings), 'unfixed': 0,
            'notes': [], **extra}


def item(category, package='busybox', version='1.38.0-r9', cve='CVE-2026-38753', kind='apk',
         fixed=('1.38.0-r10',)):
    return {'category': category, 'id': cve, 'severity': 'High', 'package': package, 'version': version,
            'type': kind, 'fixed': list(fixed), 'locations': ['/usr/local/bin/x']}


class PlanTests(unittest.TestCase):
    def test_only_floating_tags_are_scanned_once_per_digest(self):
        tags = [tag('latest'), tag('1'), tag('1.27'), tag('1.27-dev', 'sha256:b'),
                tag('1.27-amd64', 'sha256:c'), tag('1.27-r11'), tag('1.27.5-r1'), tag('1.27.5'),
                tag('1.27-0.1.11', 'sha256:d'), tag('1-dev-0.1.11', 'sha256:e'),
                tag('3.25-build-50202889801-1-arm64', 'sha256:f'), tag('8.4-dev-macos', 'sha256:g')]
        targets = vuln.select_targets('wodby/go', tags)
        self.assertEqual([(t['digest'], t['tags']) for t in targets],
                         [('sha256:a', ['latest', '1', '1.27']), ('sha256:b', ['1.27-dev'])])
        self.assertEqual(targets[0]['arches'], ['amd64', 'arm64'])
        self.assertEqual(targets[0]['updated'], '2026-12-18')

    def test_single_architecture_images_are_scanned_on_that_architecture_only(self):
        targets = vuln.select_targets('wodby/edge-alpine', [tag('latest', arches=('amd64',))])
        self.assertEqual(targets[0]['arches'], ['amd64'])
        self.assertEqual(vuln.select_targets('wodby/x', [tag('latest', arches=('s390x',))]), [])

    def test_shards_spread_each_architecture_evenly(self):
        targets = [{'image': 'wodby/a', 'digest': f'sha256:{i}', 'arches': ['amd64', 'arm64']}
                   for i in range(5)] + [{'image': 'wodby/b', 'digest': 'sha256:x', 'arches': ['amd64']}]
        assignments = vuln.shard_targets(targets, 2)
        amd64 = [s for (_, _, arch), s in assignments.items() if arch == 'amd64']
        arm64 = [s for (_, _, arch), s in assignments.items() if arch == 'arm64']
        self.assertEqual(sorted(amd64), [0, 0, 0, 1, 1, 1])
        self.assertEqual(sorted(arm64), [0, 0, 0, 1, 1])

    def test_hub_retries_rate_limited_requests(self):
        hub = vuln.Hub(sleep=lambda seconds: None)
        limited = urllib.error.HTTPError('u', 429, 'Too Many Requests', {'Retry-After': '1'}, None)
        response = io.BytesIO(b'{"results": []}')
        response.__enter__ = lambda self=response: self
        response.__exit__ = lambda *a: None
        with patch.object(vuln.urllib.request, 'urlopen', side_effect=[limited, response]) as urlopen:
            self.assertEqual(hub.get('https://hub.docker.com/v2/x'), {'results': []})
        self.assertEqual(urlopen.call_count, 2)

    @staticmethod
    def response(payload):
        body = io.BytesIO(json.dumps(payload).encode())
        body.__enter__ = lambda self=body: self
        body.__exit__ = lambda *a: None
        return body

    def test_hub_logs_in_with_an_access_token(self):
        with patch.object(vuln.urllib.request, 'urlopen', return_value=self.response({'access_token': 't1'})) as urlopen:
            hub = vuln.Hub('wodby', 'dckr_oat_example')
        self.assertEqual((hub.token, hub.warnings), ('t1', []))
        request = urlopen.call_args.args[0]
        self.assertTrue(request.full_url.endswith('/v2/auth/token'))
        self.assertEqual(json.loads(request.data), {'identifier': 'wodby', 'secret': 'dckr_oat_example'})

    def test_hub_falls_back_to_password_login(self):
        rejected = urllib.error.HTTPError('u', 401, 'Unauthorized', {}, None)
        with patch.object(vuln.urllib.request, 'urlopen', side_effect=[rejected, self.response({'token': 't2'})]) as urlopen:
            hub = vuln.Hub('wodby', 'password')
        self.assertEqual(hub.token, 't2')
        self.assertTrue(urlopen.call_args.args[0].full_url.endswith('/v2/users/login'))

    def test_failed_login_lists_tags_anonymously_with_a_warning(self):
        rejected = urllib.error.HTTPError('u', 401, 'Unauthorized', {}, None)
        with patch.object(vuln.urllib.request, 'urlopen', side_effect=[rejected, rejected]):
            hub = vuln.Hub('wodby', 'wrong')
        self.assertIsNone(hub.token)
        self.assertEqual(len(hub.warnings), 1)
        self.assertIn('listing tags anonymously', hub.warnings[0])
        self.assertNotIn('wrong', hub.warnings[0])

    def test_no_credentials_means_no_login(self):
        with patch.object(vuln.urllib.request, 'urlopen') as urlopen:
            hub = vuln.Hub('', '')
        urlopen.assert_not_called()
        self.assertEqual((hub.token, hub.warnings), (None, []))

    def test_refused_token_lists_tags_anonymously(self):
        hub = vuln.Hub(sleep=lambda seconds: self.fail('a refused token is not a rate limit'))
        hub.token = 't1'
        refused = urllib.error.HTTPError('u', 403, 'Forbidden', {}, None)
        with patch.object(vuln.urllib.request, 'urlopen',
                          side_effect=[refused, self.response({'results': []}), self.response({})]) as urlopen:
            self.assertEqual(hub.get('https://hub.docker.com/v2/x'), {'results': []})
            hub.get('https://hub.docker.com/v2/y')
        sent = [call.args[0] for call in urlopen.call_args_list]
        self.assertEqual([r.has_header('Authorization') for r in sent], [True, False, False])
        self.assertIsNone(hub.token)
        self.assertEqual(len(hub.warnings), 1)
        self.assertIn('refused the access token', hub.warnings[0])

    def test_plan_fails_when_no_image_can_be_listed(self):
        with tempfile.TemporaryDirectory() as tmp:
            args = argparse.Namespace(readme='README.md', output=str(Path(tmp, 'plan.json')), shards=2,
                                      days=60, images='')
            refused = urllib.error.HTTPError('u', 500, 'Server Error', {}, None)
            with patch.dict(os.environ, {'DOCKERHUB_USERNAME': '', 'DOCKERHUB_TOKEN': '', 'GITHUB_OUTPUT': ''}), \
                    patch.object(vuln, 'catalog', return_value={'wodby/go': 'wodby/go', 'wodby/nginx': 'wodby/nginx'}), \
                    patch.object(vuln.urllib.request, 'urlopen', side_effect=refused), \
                    redirect_stdout(io.StringIO()):
                self.assertEqual(vuln.plan(args), 1)
            self.assertEqual(len(json.loads(Path(tmp, 'plan.json').read_text())['warnings']), 2)

    def test_hub_stops_at_tags_older_than_the_window(self):
        hub = vuln.Hub()
        pages = [{'results': [tag('latest'), tag('1.25', updated='2026-09-20T00:00:00Z'), tag('never')],
                  'next': 'https://hub.docker.com/v2/next'}]
        with patch.object(hub, 'get', side_effect=pages) as get:
            self.assertEqual([t['name'] for t in hub.tags('wodby/go', '2026-10-19')], ['latest'])
        self.assertEqual(get.call_count, 1)


class ParserTests(unittest.TestCase):
    def test_apk_policy_ignores_fetch_lines(self):
        self.assertEqual(vuln.parse_apk_policy(APK_POLICY),
                         {'busybox': ['1.38.0-r9', '1.38.0-r13'], 'ssl_client': ['1.38.0-r9']})

    def test_apt_policy_reads_only_the_version_table(self):
        self.assertEqual(vuln.parse_deb_policy(DEB_POLICY),
                         {'libssl3t64': ['3.5.10-1~deb13u1', '3.5.9-1~deb13u1']})


class ClassifyTests(unittest.TestCase):
    def classify(self, matches, repositories):
        return vuln.classify({'matches': list(matches),
                              'distro': {'name': 'alpine', 'version': '3.25.1'}}, repositories)

    def test_categories(self):
        repositories = Repositories({('apk', 'busybox', '1.38.0-r10'): False,
                                     ('apk', 'sqlite-libs', '3.54.1-r1'): True})
        classified = self.classify([
            match(),
            match(name='sqlite-libs', version='3.54.1-r0', fixes=('3.54.1-r1',)),
            match(name='zlib', fixes=('1.4-r0',)),
            match(name='stdlib', kind='go-module', fixes=('1.27.6',), path='/usr/local/bin/gotpl'),
        ], repositories)
        self.assertEqual([(f['package'], f['category']) for f in classified['findings']],
                         [('busybox', 'waiting'), ('sqlite-libs', 'rebuild'), ('zlib', 'unchecked'),
                          ('stdlib', 'component')])
        self.assertEqual(classified['findings'][3]['locations'], ['/usr/local/bin/gotpl'])
        self.assertEqual(classified['distro'], 'alpine 3.25.1')

    def test_unfixed_and_low_findings_are_only_counted(self):
        repositories = Repositories()
        classified = self.classify([match(state='not-fixed', fixes=()), match(severity='Medium')], repositories)
        self.assertEqual(classified['findings'], [])
        self.assertEqual(classified['unfixed'], 1)
        self.assertNotIn('ignored', classified)
        self.assertEqual(repositories.calls, [])

    def test_a_fix_is_waiting_only_when_no_listed_version_is_offered(self):
        repositories = Repositories({('apk', 'busybox', '1.38.0-r10'): False,
                                     ('apk', 'busybox', '1.37.0-r40'): True})
        classified = self.classify([match(fixes=('1.38.0-r10', '1.37.0-r40'))], repositories)
        self.assertEqual(classified['findings'][0]['category'], 'rebuild')

    def test_package_manager_errors_are_unchecked_with_a_note(self):
        classified = self.classify([match()], Repositories(error='no shell'))
        self.assertEqual(classified['findings'][0]['category'], 'unchecked')
        self.assertEqual(classified['notes'], ['Could not list apk repository versions: no shell'])

    def test_missing_matches_is_an_error(self):
        with self.assertRaises(ValueError):
            vuln.classify({}, Repositories())


class ScanTests(unittest.TestCase):
    def test_grype_failure_is_recorded_on_the_target(self):
        class Failed:
            returncode, stderr = 1, 'unauthorized'

        target = {'image': 'wodby/go', 'digest': 'sha256:a', 'tags': ['latest'], 'updated': '2026-12-18'}
        commands = []
        scanned = vuln.scan_target(target, 'arm64', 'grype', 'high',
                                   run=lambda command, **kw: commands.append(command) or Failed())
        self.assertEqual(scanned['error'], 'unauthorized')
        self.assertIn('registry:wodby/go@sha256:a', commands[0])
        self.assertEqual(commands[0][commands[0].index('--platform') + 1], 'linux/arm64')
        self.assertNotIn('--config', commands[0])


class ReportTests(unittest.TestCase):
    def test_binary_packages_of_one_source_are_listed_together(self):
        report = vuln.merge([result(findings=[item('waiting'), item('waiting', 'ssl_client')]),
                             result(image='wodby/php', findings=[item('waiting')])])
        waiting = report['sections']['waiting']
        self.assertEqual(len(waiting), 1)
        self.assertEqual(waiting[0]['packages'], ['busybox', 'ssl_client'])
        self.assertEqual(waiting[0]['images'], ['wodby/go:latest', 'wodby/php:latest'])

    def test_a_component_is_one_entry_across_images(self):
        tar = item('component', 'tar', '7.5.22', 'CVE-2026-140118', 'npm', ('8.0.0',))
        report = vuln.merge([result(image='wodby/node', findings=[tar]),
                             result(image='wodby/php', arch='amd64', findings=[tar])])
        self.assertEqual(len(report['sections']['component']), 1)
        self.assertEqual(report['sections']['component'][0]['images'],
                         ['wodby/node:latest (arm64)', 'wodby/php:latest (amd64)'])

    def test_only_actionable_findings_missing_from_the_previous_report_are_new(self):
        results = [result(findings=[item('rebuild', 'sqlite-libs'), item('waiting')]),
                   result(image='wodby/php', findings=[item('component', 'stdlib', 'go1.16', kind='go-module')])]
        first = vuln.merge(results)
        self.assertEqual(vuln.new_actionable(first), 2)
        self.assertEqual(vuln.new_actionable(vuln.merge(results, set(first['keys']))), 0)
        added = results + [result(image='wodby/node', findings=[item('rebuild', 'zlib')])]
        self.assertEqual(vuln.new_actionable(vuln.merge(added, set(first['keys']))), 1)

    def test_rendered_sections_skip_empty_ones_and_mark_new_items(self):
        report = vuln.merge([result(findings=[item('rebuild', 'curl', '7.80.0-r4')], updated='2026-10-24'),
                             {'image': 'wodby/x', 'digest': 'sha256:z', 'tags': ['latest'], 'arch': 'amd64',
                              'error': 'unauthorized'}])
        lines = vuln.lines_for(report, today=vuln.datetime(2026, 12, 18).date())
        text = vuln.render_markdown(report)
        self.assertIn('**New:** `wodby/go:latest` arm64 (also 1), published 2026-10-24, '
                      'not rebuilt for 55 days: 1 package (1 CVE): `curl` 7.80.0-r4', text)
        self.assertIn('`wodby/x:latest` amd64: scan failed: unauthorized', text)
        self.assertNotIn('## Bundled components', text)
        self.assertEqual([title for title, _, items in lines if items],
                         ['Fixed packages the published image lacks', 'Could not check'])
        self.assertIn('<strong>New:</strong>', vuln.render_html(report))

    def test_email_is_sent_only_for_new_actionable_findings(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / 'results').mkdir()
            (root / 'results' / 'arm64.json').write_text(json.dumps(
                {'results': [result(findings=[item('rebuild', 'zlib')])]}))
            args = ['report', '--results', str(root / 'results'), '--output-dir', str(root / 'out'),
                    '--send-email']
            with patch('image_report_email.send_email', return_value=True) as send, \
                    patch('sys.stdout', new_callable=io.StringIO):
                vuln.main(args)
                self.assertEqual(send.call_count, 1)
                self.assertIn('1 new actionable', send.call_args.args[0])
                previous = root / 'out' / 'image-vulnerability-report.json'
                vuln.main(args + ['--previous', str(previous)])
                self.assertEqual(send.call_count, 1)

    def test_missing_shard_results_are_reported(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / 'results').mkdir()
            (root / 'plan.json').write_text(json.dumps({'targets': [
                {'image': 'wodby/go', 'digest': 'sha256:a', 'arches': ['amd64', 'arm64']}],
                'warnings': ['`wodby/x` has no floating tags updated in the last 60 days']}))
            with patch('sys.stdout', new_callable=io.StringIO):
                vuln.main(['report', '--results', str(root / 'results'), '--plan', str(root / 'plan.json'),
                           '--output-dir', str(root / 'out')])
            notes = json.loads((root / 'out' / 'image-vulnerability-report.json').read_text())['notes']
            self.assertEqual(notes, ['`wodby/x` has no floating tags updated in the last 60 days',
                                     '2 of 2 planned scans returned no result; a scan job failed or timed out.'])


if __name__ == '__main__':
    unittest.main()
