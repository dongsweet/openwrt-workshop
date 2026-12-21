#!/usr/bin/env python3
"""Tests for tools/pkg_audit.py.

Standard library only, so the suite runs anywhere the audit itself runs:

    python3 tools/test_pkg_audit.py -v

Each test builds a throwaway package tree in a temporary directory and asserts
on the findings the auditor emits, in both the positive and the negative
direction, because a checker that reports nothing is indistinguishable from a
checker that is broken.
"""

from __future__ import annotations

import shutil
import sys
import unittest
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import pkg_audit as audit  # noqa: E402


WORKSPACE = Path(__file__).resolve().parent.parent
SCRATCH_ROOT = WORKSPACE / ".tmp"


def make_scratch() -> Path:
    """Create a scratch directory inside the workspace.

    Two constraints meet here: nested directory creation under the system temp
    directory is blocked by the file sandbox, and ``tempfile.mkdtemp`` (which
    calls ``os.mkdir(..., 0o700)``) yields a Windows DACL that cannot be
    extended with children under the sandbox token. An ignored workspace folder
    created with the default mode satisfies both.
    """
    SCRATCH_ROOT.mkdir(parents=True, exist_ok=True)
    scratch = SCRATCH_ROOT / f"pkg-audit-{uuid.uuid4().hex[:8]}"
    scratch.mkdir()
    return scratch


CLEAN_MAKEFILE = """\
include $(TOPDIR)/rules.mk

PKG_NAME:=demo
PKG_VERSION:=1.2.3
PKG_RELEASE:=4
PKG_LICENSE:=MIT
PKG_MAINTAINER:=Someone <someone@example.org>
PKGARCH:=all

include $(INCLUDE_DIR)/package.mk

define Package/demo
  SECTION:=net
  CATEGORY:=Network
  TITLE:=Demo package
  DEPENDS:=+libfoo +libbar:libc +CONDITION:libbaz
endef

define Package/demo/conffiles
/etc/demo/demo.conf
endef

define Package/demo/install
\t$(INSTALL_BIN) ./files/usr/bin/demo $(1)/usr/bin/
\t$(INSTALL_DATA) ./files/etc/demo/*.conf $(1)/etc/demo/
endef

$(eval $(call BuildPackage,demo))
"""

LUCI_MAKEFILE = """\
include $(TOPDIR)/rules.mk

PKG_NAME:=luci-app-demo
PKG_VERSION:=0.9.0
PKG_RELEASE:=2
PKG_LICENSE:=Apache-2.0

LUCI_TITLE:=LuCI demo
LUCI_DEPENDS:=+luci-base +rpcd-mod-ucode
LUCI_PKGARCH:=all

include $(TOPDIR)/feeds/luci/luci.mk

define Package/luci-app-demo/install
\t$(INSTALL_DIR) $(1)/usr/share/luci/menu.d
\t$(INSTALL_DATA) ./root/usr/share/luci/menu.d/luci-app-demo.json $(1)/usr/share/luci/menu.d/
endef
"""


def write_tree(root: Path, files: dict[str, str | bytes]) -> Path:
    for rel, content in files.items():
        path = root / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        if isinstance(content, bytes):
            path.write_bytes(content)
        else:
            path.write_text(content, encoding="utf-8")
    return root


class GlobMatchingTest(unittest.TestCase):
    def test_star_stays_within_one_segment(self):
        self.assertTrue(audit.glob_match("files/etc/demo/a.conf", "files/etc/demo/*.conf"))
        self.assertFalse(audit.glob_match("files/etc/demo/sub/a.conf", "files/etc/demo/*.conf"))

    def test_exact_paths_and_directories(self):
        self.assertTrue(audit.glob_match("files/usr/bin/demo", "files/usr/bin/demo"))
        self.assertFalse(audit.glob_match("files/usr/bin/demo2", "files/usr/bin/demo"))
        self.assertTrue(audit.matches_any("files/etc/demo/a.conf", ["files/etc/demo"]))

    def test_ref_satisfied(self):
        rels = ["files/etc/demo/a.conf", "files/etc/demo/b.conf"]
        self.assertTrue(audit.ref_satisfied("files/etc/demo/*.conf", rels))
        self.assertTrue(audit.ref_satisfied("files/etc/demo", rels))
        self.assertFalse(audit.ref_satisfied("files/etc/demo/*.ini", rels))
        self.assertFalse(audit.ref_satisfied("files/usr/bin/missing", rels))


class DependencyParsingTest(unittest.TestCase):
    def test_split_depends(self):
        self.assertEqual(
            audit.split_depends("+libfoo +libbar:libc +CONDITION:libbaz"),
            ["libfoo", "libbar", "libbaz"],
        )

    def test_split_depends_ignores_negatives_and_plain_words(self):
        self.assertEqual(audit.split_depends("-foo bar +baz"), ["baz"])

    def test_variable_expansion(self):
        self.assertEqual(audit.expand("$(PKG_NAME)-$(PKG_VERSION)", {"PKG_NAME": "a", "PKG_VERSION": "1"}),
                         "a-1")
        self.assertEqual(audit.expand("$(UNKNOWN)", {}), "$(UNKNOWN)")


class MakefileParsingTest(unittest.TestCase):
    def setUp(self):
        self.tmp = make_scratch()
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)

    def test_plain_package(self):
        root = write_tree(self.tmp / "demo", {"Makefile": CLEAN_MAKEFILE})
        parsed = audit.parse_makefile(root / "Makefile")
        self.assertEqual(parsed["variables"]["PKG_NAME"], "demo")
        self.assertEqual(parsed["buildpackages"], ["demo"])
        self.assertFalse(parsed["luci"])
        self.assertFalse(parsed["auto_install"])
        subs = audit.parse_subpackages(parsed)
        self.assertEqual([s.name for s in subs], ["demo"])
        self.assertEqual(subs[0].depends, ["libfoo", "libbar", "libbaz"])
        self.assertEqual(subs[0].title, "Demo package")

    def test_luci_variables_inherited_by_explicit_block(self):
        """An explicit Package/ block must not shadow LUCI_DEPENDS."""
        root = write_tree(self.tmp / "luci", {"Makefile": LUCI_MAKEFILE})
        parsed = audit.parse_makefile(root / "Makefile")
        self.assertTrue(parsed["luci"])
        self.assertFalse(parsed["auto_install"])
        subs = audit.parse_subpackages(parsed)
        self.assertEqual(len(subs), 1)
        self.assertEqual(subs[0].name, "luci-app-demo")
        self.assertEqual(subs[0].depends, ["luci-base", "rpcd-mod-ucode"])
        self.assertEqual(subs[0].title, "LuCI demo")

    def test_luci_package_without_install_block_is_auto_installed(self):
        makefile = LUCI_MAKEFILE.split("define Package/luci-app-demo/install")[0]
        root = write_tree(self.tmp / "luci2", {"Makefile": makefile})
        parsed = audit.parse_makefile(root / "Makefile")
        self.assertTrue(parsed["auto_install"])

    def test_define_header_with_variable_reference(self):
        """``define Package/$(PKG_NAME)/conffiles`` must not be skipped."""
        makefile = """\
include $(TOPDIR)/rules.mk
PKG_NAME:=luci-app-var
PKG_VERSION:=1.0.0
PKG_RELEASE:=1

define Package/$(PKG_NAME)/conffiles
/etc/config/var
endef

include $(TOPDIR)/feeds/luci/luci.mk
"""
        root = write_tree(self.tmp / "luci3", {"Makefile": makefile})
        pkg, _ = audit.audit_package(root)
        self.assertEqual([s.name for s in pkg.subpackages], ["luci-app-var"])
        self.assertEqual(pkg.conffiles, ["/etc/config/var"])
        self.assertTrue(pkg.hooks.get("conffiles"))


class AuditPackageTest(unittest.TestCase):
    def setUp(self):
        self.tmp = make_scratch()
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)

    def audit(self, files: dict[str, str | bytes]) -> tuple[audit.Package, list[audit.Finding]]:
        root = write_tree(self.tmp / "demo", files)
        return audit.audit_package(root)

    def codes(self, findings: list[audit.Finding]) -> set[str]:
        return {f.code for f in findings}

    def clean_tree(self) -> dict[str, str]:
        return {
            "Makefile": CLEAN_MAKEFILE,
            "LICENSE": "MIT License\n",
            "files/usr/bin/demo": "#!/bin/sh\ntrue\n",
            "files/etc/demo/demo.conf": "config demo\n\toption enabled '1'\n",
            "files/etc/demo/extra.conf": "config extra\n",
            "README.md": "# demo\n",
        }

    def test_clean_package_has_no_findings(self):
        pkg, findings = self.audit(self.clean_tree())
        self.assertEqual(findings, [], [f.message for f in findings])
        self.assertEqual(pkg.name, "demo")
        self.assertEqual(pkg.conffiles, ["/etc/demo/demo.conf"])
        self.assertEqual(pkg.install_refs, ["files/usr/bin/demo", "files/etc/demo/*.conf"])

    def test_missing_install_source_is_an_error(self):
        files = self.clean_tree()
        files["Makefile"] = CLEAN_MAKEFILE.replace("./files/usr/bin/demo", "./files/usr/bin/missing")
        _, findings = self.audit(files)
        errors = [f for f in findings if f.severity == "error"]
        self.assertEqual(self.codes(errors), {"install-path-missing"})
        self.assertIn("missing", errors[0].message)

    def test_glob_install_rule_is_not_reported_missing(self):
        """Regression: globbing install rules must not be treated as absent paths."""
        _, findings = self.audit(self.clean_tree())
        self.assertNotIn("install-path-missing", self.codes(findings))

    def test_uninstalled_file_is_an_orphan(self):
        files = self.clean_tree()
        files["files/usr/share/demo/orphan.txt"] = "left behind\n"
        pkg, findings = self.audit(files)
        self.assertIn("files/usr/share/demo/orphan.txt", pkg.orphan_files)
        self.assertIn("orphan-files", self.codes(findings))

    def test_conffile_without_source_is_an_error(self):
        files = self.clean_tree()
        del files["files/etc/demo/demo.conf"]
        files["files/etc/demo/other.conf"] = "config other\n"
        _, findings = self.audit(files)
        self.assertIn("conffile-source-missing", self.codes(findings))

    def test_declared_license_without_text(self):
        files = self.clean_tree()
        del files["LICENSE"]
        _, findings = self.audit(files)
        self.assertIn("license-text-missing", self.codes(findings))

    def test_metadata_gaps(self):
        makefile = CLEAN_MAKEFILE.replace("PKG_LICENSE:=MIT\n", "").replace(
            "PKG_MAINTAINER:=Someone <someone@example.org>\n", "")
        files = self.clean_tree()
        files["Makefile"] = makefile
        _, findings = self.audit(files)
        self.assertIn("missing-license", self.codes(findings))
        self.assertIn("missing-maintainer", self.codes(findings))

    def test_invalid_luci_menu_json(self):
        files = self.clean_tree()
        files["root/usr/share/luci/menu.d/demo.json"] = '{"admin/x": '
        files["Makefile"] = CLEAN_MAKEFILE.replace(
            "$(eval $(call BuildPackage,demo))", "")
        _, findings = self.audit(files)
        self.assertIn("menu-json-invalid", self.codes(findings))

    def test_stray_top_level_file(self):
        files = self.clean_tree()
        files["notes.txt"] = "scratch\n"
        _, findings = self.audit(files)
        self.assertIn("stray-files", self.codes(findings))

    def test_uciconfig_without_conffiles_entry(self):
        files = self.clean_tree()
        files["Makefile"] = CLEAN_MAKEFILE.split("define Package/demo/conffiles")[0] + """\
define Package/demo/install
\t$(INSTALL_BIN) ./files/usr/bin/demo $(1)/usr/bin/
\t$(INSTALL_CONF) ./files/etc/config/demo $(1)/etc/config/
endef

$(eval $(call BuildPackage,demo))
"""
        files["files/etc/config/demo"] = "config demo\n"
        _, findings = self.audit(files)
        self.assertIn("config-not-conffile", self.codes(findings))


class SecretScanTest(unittest.TestCase):
    def setUp(self):
        self.tmp = make_scratch()
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)

    def scan(self, files: dict[str, str]) -> list[audit.Finding]:
        root = write_tree(self.tmp / "pkg", files)
        collected = audit.collect_files(root)
        return audit.scan_secrets(root, collected)

    def test_literal_password_is_reported(self):
        findings = self.scan({"a.sh": 'password="hunter2hunter2"\n'})
        self.assertEqual([f.code for f in findings], ["secret-generic-credential"])

    def test_shell_variable_is_not_reported(self):
        findings = self.scan({"a.sh": 'password="$(read_password)"\n'
                                      '[ "$password" != "$other" ] && return 1\n'})
        self.assertEqual(findings, [])

    def test_placeholder_proxy_uri_is_not_reported(self):
        findings = self.scan({"tests/t.sh": "echo 'trojan://pw@example.net:443#x'\n"})
        self.assertEqual(findings, [])

    def test_private_key_is_an_error(self):
        findings = self.scan({"key.txt": "-----BEGIN OPENSSH PRIVATE KEY-----\nabc\n"})
        self.assertEqual([f.severity for f in findings], ["error"])


class RealRepositoryTest(unittest.TestCase):
    """Smoke test against the actual feed, if it is checked out."""

    def setUp(self):
        self.packages = Path(__file__).resolve().parent.parent / "packages"
        if not self.packages.is_dir():
            self.skipTest("packages/ not present")

    def test_repository_audits_without_errors(self):
        packages, findings = [], []
        for pkgdir in sorted(p for p in self.packages.iterdir() if p.is_dir()):
            pkg, found = audit.audit_package(pkgdir)
            packages.append(pkg)
            findings.extend(found)
        errors = [f for f in findings if f.severity == "error"]
        self.assertEqual(errors, [], [f"{f.package}: {f.message}" for f in errors])
        names = {sub.name for pkg in packages for sub in pkg.subpackages}
        self.assertIn("v2rayb", names)

    def test_markdown_report_renders(self):
        pkgdir = next(p for p in sorted(self.packages.iterdir()) if p.is_dir())
        pkg, findings = audit.audit_package(pkgdir)
        text = audit.render_markdown([pkg], findings, self.packages)
        self.assertIn("# OpenWrt package feed audit", text)
        self.assertIn("| Directory | Packages |", text)


if __name__ == "__main__":
    unittest.main(verbosity=2)
