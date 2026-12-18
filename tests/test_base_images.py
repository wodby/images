"""Exercise pin transitions and ensure failed lookups cannot advance build inputs."""
import importlib.util
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("base_images", Path(__file__).parents[1] / "scripts/base_images.py")
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
A = "sha256:" + "a" * 64
B = "sha256:" + "b" * 64
C = "sha256:" + "c" * 64
D = "sha256:" + "d" * 64
# Platform lookups would reach the registry; unknown keeps a digest change a change.
UNKNOWN = lambda repository, digest: None


class PinTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.path = Path(self.tmp.name) / "base-images.mk"

    def write(self, pins, repository="php", suffix="-fpm-alpine"):
        self.path.write_text(
            f"BASE_IMAGE_REPOSITORY := {repository}\nBASE_IMAGE_VERSION_SUFFIX := {suffix}\n\n"
            + "".join(f"BASE_IMAGE_DIGEST_{tag} := {digest}\n" for tag, digest in pins.items())
            + '\nBASE_IMAGE = $(BASE_IMAGE_REPOSITORY):$(BASE_IMAGE_TAG)@$(or $(BASE_IMAGE_DIGEST_$(BASE_IMAGE_TAG)),$(error Missing pin))\n'
        )
        return module.BaseImages(self.path)

    def test_refresh_uses_exact_tags_and_is_idempotent(self):
        pins = self.write({"8.5.10-fpm-alpine": A, "8.4.25-fpm-alpine": B})
        seen = []
        def resolve(repo, tag):
            seen.append((repo, tag))
            return B
        changed = pins.update("refresh", resolver=resolve, platforms=UNKNOWN)
        self.assertEqual(seen, [("php", "8.5.10-fpm-alpine"), ("php", "8.4.25-fpm-alpine")])
        self.assertEqual(len(changed), 1)
        self.assertEqual(module.BaseImages(self.path).ref_for_line("8.5"), "php:8.5.10-fpm-alpine@" + B)
        before = self.path.stat().st_mtime_ns
        self.assertEqual(module.BaseImages(self.path).update("refresh", resolver=resolve, platforms=UNKNOWN), [])
        self.assertEqual(before, self.path.stat().st_mtime_ns)

    def test_failed_or_invalid_lookup_preserves_every_pin(self):
        for failure in [ValueError("upstream unavailable"), "not-a-digest"]:
            with self.subTest(failure=failure):
                pins = self.write({"8.5.10-fpm-alpine": A, "8.4.25-fpm-alpine": A})
                before = self.path.read_bytes()
                def resolve(repo, tag):
                    if tag.startswith("8.5"):
                        return B
                    if isinstance(failure, Exception):
                        raise failure
                    return failure
                with self.assertRaises(ValueError):
                    pins.update("refresh", resolver=resolve, platforms=UNKNOWN)
                self.assertEqual(before, self.path.read_bytes())
                self.assertFalse(list(self.path.parent.glob(".base-images-*")))

    def test_version_change_keeps_the_build_variant(self):
        pins = self.write({"8.5.10-fpm-alpine": A, "8.4.25-fpm-alpine": A})
        seen = []
        def resolve(repo, tag):
            seen.append(tag)
            return B
        pins.update("version", "8.5.10", "8.5.11", resolve)
        current = module.BaseImages(self.path)
        self.assertEqual(seen, ["8.5.11-fpm-alpine"])
        self.assertEqual(current.pins, {"8.5.11-fpm-alpine": B, "8.4.25-fpm-alpine": A})
        with self.assertRaises(ValueError):
            current.update("version", "8.5.10", "8.5.12", resolve)

    def test_stability_update_covers_all_variants_and_lines(self):
        tags = ["8.5", "8.5-dev", "8.5-dev-macos", "8.4"]
        initial = {tag: A for tag in tags}
        initial.update({tag + "-4.70.0": A for tag in tags})
        pins = self.write(initial, "wodby/php", "")
        seen = []
        def resolve(repo, tag):
            seen.append(tag)
            return B
        pins.update("stability", new="4.71.0", resolver=resolve)
        current = module.BaseImages(self.path)
        self.assertEqual(set(seen), {tag + "-4.71.0" for tag in tags})
        self.assertEqual(current.ref_for_line("8.5", "4.71.0"), "wodby/php:8.5-4.71.0@" + B)
        self.assertTrue(all(current.pins[tag] == A for tag in tags))
        self.assertFalse(any(tag.endswith("4.70.0") for tag in current.pins))

    def test_incomplete_stability_publication_does_not_change_pins(self):
        pins = self.write({"8.5": A, "8.5-dev": A}, "wodby/php", "")
        before = self.path.read_bytes()
        def resolve(repo, tag):
            if "-dev-" in tag:
                raise ValueError("variant not published")
            return B
        with self.assertRaises(ValueError):
            pins.update("stability", new="4.71.0", resolver=resolve)
        self.assertEqual(before, self.path.read_bytes())

    def test_revision_update_replaces_legacy_and_prior_revision_pins(self):
        tags = ["8.5", "8.5-dev", "8.5-dev-macos", "8.4"]
        initial = {tag: A for tag in tags}
        initial.update({tag + "-4.71.0": A for tag in tags})
        self.write(initial, "wodby/php", "")
        for release in ("r0", "r1", "r23"):
            seen = []
            def resolve(repo, tag):
                seen.append(tag)
                return B
            module.BaseImages(self.path).update("stability", new=release, resolver=resolve)
            current = module.BaseImages(self.path)
            self.assertEqual(set(seen), {tag + "-" + release for tag in tags})
            self.assertEqual(set(current.pins), set(tags) | set(seen))
            self.assertEqual(current.ref_for_line("8.5", release), "wodby/php:8.5-" + release + "@" + B)
        before = self.path.read_bytes()
        for invalid in ("r01", "r-1", "8.5-r1"):
            with self.assertRaises(ValueError):
                module.BaseImages(self.path).update("stability", new=invalid)
            self.assertEqual(self.path.read_bytes(), before)

    def test_make_consumes_the_pin_and_rejects_missing_versions(self):
        self.write({"8.5.10-fpm-alpine": A})
        makefile = self.path.parent / "Makefile"
        makefile.write_text('include base-images.mk\nprint:\n\t@echo "$(BASE_IMAGE)"\n')
        result = subprocess.run(["make", "-s", "print", "BASE_IMAGE_TAG=8.5.10-fpm-alpine"], cwd=self.path.parent, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "php:8.5.10-fpm-alpine@" + A)
        result = subprocess.run(["make", "-s", "print", "BASE_IMAGE_TAG=8.5.99-fpm-alpine"], cwd=self.path.parent, capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Missing pin", result.stderr)

    def test_rejects_duplicate_and_malformed_pins(self):
        self.write({"8.5.10-fpm-alpine": A})
        with self.path.open("a") as stream:
            stream.write(f"BASE_IMAGE_DIGEST_8.5.10-fpm-alpine := {A}\n")
        with self.assertRaises(ValueError):
            module.BaseImages(self.path)
        self.path.write_text(self.path.read_text().replace(A, "sha256:bad"))
        with self.assertRaises(ValueError):
            module.BaseImages(self.path)

    def test_builder_refresh_and_runtime_refresh_are_atomic(self):
        self.write({"8.4.11": A}, "mysql", "")
        with self.path.open("a") as stream:
            stream.write(f"BUILD_IMAGE_GOSU := golang:alpine@{A}\n")
        pins = module.BaseImages(self.path)
        before = self.path.read_bytes()
        def failing(repo, tag):
            if repo == "golang":
                raise ValueError("builder unavailable")
            return B
        with self.assertRaises(ValueError):
            pins.update("refresh", resolver=failing, platforms=UNKNOWN)
        self.assertEqual(before, self.path.read_bytes())
        changes = pins.update("refresh", resolver=lambda repo, tag: B, platforms=UNKNOWN)
        self.assertEqual(len(changes), 2)
        current = module.BaseImages(self.path)
        self.assertEqual(current.builders["BUILD_IMAGE_GOSU"], ("golang", "alpine", B))
        self.assertEqual(current.pins["8.4.11"], B)

    def test_refresh_keeps_pins_when_build_platforms_are_unchanged(self):
        # Another platform or an attestation moved the index digest; amd64 and arm64 did not change.
        pins = self.write({"8.5.14-fpm-alpine": A, "8.4.29-fpm-alpine": B})
        with self.path.open("a") as stream:
            stream.write(f"BUILD_IMAGE_GOSU := golang:alpine@{A}\n")
        pins = module.BaseImages(self.path)
        before = self.path.read_bytes()
        seen = []
        def platforms(repository, digest):
            seen.append((repository, digest))
            return {"amd64": C, "arm64": D}
        self.assertEqual(pins.update("refresh", resolver=lambda repo, tag: D, platforms=platforms), [])
        self.assertEqual(before, self.path.read_bytes())
        self.assertIn(("php", A), seen)
        self.assertIn(("golang", A), seen)

    def test_refresh_moves_pins_when_a_build_platform_changed(self):
        pins = self.write({"8.5.14-fpm-alpine": A, "8.4.29-fpm-alpine": B})
        manifests = {A: {"amd64": C, "arm64": D}, B: {"amd64": C, "arm64": D}, D: {"amd64": C, "arm64": C}}
        changes = pins.update("refresh", resolver=lambda repo, tag: D, platforms=lambda repo, digest: manifests[digest])
        self.assertEqual(len(changes), 2)
        self.assertEqual(module.BaseImages(self.path).pins, {"8.5.14-fpm-alpine": D, "8.4.29-fpm-alpine": D})

    def test_refresh_moves_pins_it_cannot_compare(self):
        # A single-platform image, a missing build platform or a deleted old digest.
        pins = self.write({"8.5.14-fpm-alpine": A})
        changes = pins.update("refresh", resolver=lambda repo, tag: B,
                              platforms=lambda repo, digest: None if digest == A else {"amd64": C, "arm64": D})
        self.assertEqual(len(changes), 1)
        self.assertEqual(module.BaseImages(self.path).pins, {"8.5.14-fpm-alpine": B})

    def test_platform_lookup_reads_only_build_architectures(self):
        def manifest(items, media="application/vnd.oci.image.index.v1+json"):
            return module.json.dumps({"mediaType": media, "manifests": items})
        amd64 = {"platform": {"os": "linux", "architecture": "amd64"}, "digest": C}
        arm64 = {"platform": {"os": "linux", "architecture": "arm64", "variant": "v8"}, "digest": D}
        other = {"platform": {"os": "linux", "architecture": "arm", "variant": "v6"}, "digest": A}
        attestation = {"platform": {"os": "unknown", "architecture": "unknown"}, "digest": B,
                       "annotations": {"vnd.docker.reference.type": "attestation-manifest"}}
        cases = [
            (manifest([amd64, attestation, other, arm64]), {"amd64": C, "arm64": D}),
            (manifest([amd64, attestation]), None),
            (manifest([amd64, arm64, dict(arm64, digest=A)]), None),
            (module.json.dumps({"mediaType": "application/vnd.oci.image.manifest.v1+json", "layers": []}), None),
        ]
        for stdout, expected in cases:
            with self.subTest(expected=expected):
                result = subprocess.CompletedProcess([], 0, stdout, "")
                with patch.object(module.subprocess, "run", return_value=result) as run:
                    self.assertEqual(module.resolve_platforms("php", A), expected)
                self.assertEqual(run.call_args.args[0][:4], ["docker", "buildx", "imagetools", "inspect"])
                self.assertEqual(run.call_args.args[0][4], "php@" + A)

    def test_platform_lookup_treats_missing_digests_as_unknown_and_retries_errors(self):
        missing = subprocess.CompletedProcess([], 1, "", "ERROR: docker.io/library/php@sha256:aaa: not found")
        with patch.object(module.subprocess, "run", return_value=missing):
            self.assertIsNone(module.resolve_platforms("php", A))
        failed = subprocess.CompletedProcess([], 1, "", "ERROR: unexpected status 503")
        with patch.object(module.subprocess, "run", return_value=failed) as run, patch.object(module.time, "sleep"):
            with self.assertRaises(ValueError):
                module.resolve_platforms("php", A)
        self.assertEqual(run.call_count, 4)

    def test_line_selection_has_exact_boundaries(self):
        pins = self.write({"8.5.10-fpm-alpine": A, "8.50.1-fpm-alpine": B})
        self.assertEqual(pins.ref_for_line("8.5"), "php:8.5.10-fpm-alpine@" + A)
        with self.assertRaises(ValueError):
            pins.ref_for_line("8.4")
        with self.assertRaises(ValueError):
            pins.ref_for_line("8")


if __name__ == "__main__":
    unittest.main()
