#!/usr/bin/env python3
"""Tests for tools/dep_graph.py.

Standard library only, so the suite runs anywhere the graph tool runs:

    python3 tools/test_dep_graph.py -v

Every test builds a throwaway package tree and asserts on the graph and the
findings, in both directions: a checker that never reports and a checker that
always reports are equally useless, so each detection rule gets a positive case
and a case proving it stays quiet when the tree is fine.
"""

from __future__ import annotations

import shutil
import sys
import unittest
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import dep_graph as graph  # noqa: E402


WORKSPACE = Path(__file__).resolve().parent.parent
SCRATCH_ROOT = WORKSPACE / ".tmp"

#: Every scratch tree created by a test, removed in ``tearDownModule`` so a test
#: run does not leave dozens of directories behind for the next one.
CREATED: list[Path] = []


def make_scratch() -> Path:
    """Create a scratch tree inside the workspace.

    The system temp directory is avoided for the same reason as in
    test_pkg_audit.py: nested creation and tempfile's restrictive DACL are both
    awkward under the Windows file sandbox.
    """
    SCRATCH_ROOT.mkdir(parents=True, exist_ok=True)
    scratch = SCRATCH_ROOT / f"dep-graph-{uuid.uuid4().hex[:8]}"
    scratch.mkdir()
    CREATED.append(scratch)
    return scratch


def tearDownModule() -> None:
    for path in CREATED:
        shutil.rmtree(path, ignore_errors=True)
    CREATED.clear()
    # Leave no empty ``.tmp`` behind if this suite created it and nothing else
    # is using it; failure to remove it is not worth failing the run over.
    try:
        SCRATCH_ROOT.rmdir()
    except OSError:
        pass


PLAIN_MAKEFILE = """\
include $(TOPDIR)/rules.mk

PKG_NAME:={name}
PKG_VERSION:=1.0.0
PKG_RELEASE:=1
PKG_LICENSE:=MIT
PKG_MAINTAINER:=Test <test@example.org>
PKGARCH:=all

include $(INCLUDE_DIR)/package.mk

define Package/{name}
  SECTION:=net
  CATEGORY:=Network
  TITLE:=Test package {name}
  DEPENDS:={depends}
endef

define Package/{name}/install
  $(INSTALL_DIR) $(1)/usr/bin
endef

$(eval $(call BuildPackage,{name}))
"""


def write_pkg(root: Path, name: str, depends: str = "") -> Path:
    pkgdir = root / name
    pkgdir.mkdir(parents=True)
    (pkgdir / "Makefile").write_text(
        PLAIN_MAKEFILE.format(name=name, depends=depends), encoding="utf-8")
    return pkgdir


def write_makefile(root: Path, dirname: str, text: str) -> Path:
    pkgdir = root / dirname
    pkgdir.mkdir(parents=True)
    (pkgdir / "Makefile").write_text(text, encoding="utf-8")
    return pkgdir


def codes(findings) -> list[str]:
    return [f.code for f in findings]


class GraphConstructionTests(unittest.TestCase):
    def test_nodes_and_edges_from_depends(self):
        root = make_scratch()
        write_pkg(root, "alpha", "+beta")
        write_pkg(root, "beta")

        result = graph.analyse(root)

        self.assertEqual(sorted(result["nodes"]), ["alpha", "beta"])
        self.assertEqual(result["nodes"]["alpha"].deps, ["beta"])
        self.assertEqual(result["nodes"]["beta"].deps, [])

    def test_build_order_puts_dependencies_first(self):
        root = make_scratch()
        # Written in reverse dependency order on purpose: the sort must not
        # depend on directory naming.
        write_pkg(root, "zc", "+yb")
        write_pkg(root, "yb", "+xa")
        write_pkg(root, "xa")

        result = graph.analyse(root)
        flat = [unit[0] for unit in result["order"]]

        self.assertEqual(flat, ["xa", "yb", "zc"])

    def test_multi_subpackage_directory_does_not_self_depend(self):
        root = make_scratch()
        write_makefile(root, "combo", """\
include $(TOPDIR)/rules.mk
PKG_NAME:=combo-core
PKG_VERSION:=1.0.0
PKG_RELEASE:=1
PKG_LICENSE:=MIT
PKG_MAINTAINER:=Test <test@example.org>
PKGARCH:=all

include $(INCLUDE_DIR)/package.mk

define Package/combo-core
  SECTION:=net
  CATEGORY:=Network
  DEPENDS:=+curl
endef

define Package/combo-ui
  SECTION:=net
  CATEGORY:=Network
  DEPENDS:=+combo-core +luci-base
endef

$(eval $(call BuildPackage,combo-core))
$(eval $(call BuildPackage,combo-ui))
""")

        result = graph.analyse(root)

        # The UI subpackage depends on the core one, but the core must not
        # inherit the UI's dependency and end up depending on itself.
        self.assertNotIn("combo-core", result["nodes"]["combo-core"].deps)
        self.assertIn("combo-core", result["nodes"]["combo-ui"].deps)
        self.assertNotIn("dependency-cycle", codes(result["findings"]))

    def test_conditional_dependency_symbol_is_recorded(self):
        root = make_scratch()
        write_pkg(root, "gamma", "+PACKAGE_luci:luci-base +delta")
        write_pkg(root, "delta")

        result = graph.analyse(root)
        edge = [e for e in result["edges"] if e.target == "luci-base"][0]

        self.assertEqual(edge.conditional, "PACKAGE_luci")
        self.assertFalse(edge.negative)


class DetectionTests(unittest.TestCase):
    def test_unknown_external_dependency_is_reported(self):
        root = make_scratch()
        write_pkg(root, "solo", "+totally-made-up-package")

        result = graph.analyse(root)

        self.assertIn("missing-dependency", codes(result["findings"]))

    def test_base_system_dependency_is_not_reported(self):
        root = make_scratch()
        write_pkg(root, "solo", "+libc +busybox +luci-base")

        result = graph.analyse(root)

        self.assertNotIn("missing-dependency", codes(result["findings"]))

    def test_allow_list_silences_expected_external(self):
        root = make_scratch()
        write_pkg(root, "solo", "+somefeedpkg")

        without = graph.analyse(root)
        self.assertIn("missing-dependency", codes(without["findings"]))

        with_allow = graph.analyse(root, {"somefeedpkg"})
        self.assertNotIn("missing-dependency", codes(with_allow["findings"]))

    def test_internal_dependency_is_never_missing(self):
        root = make_scratch()
        write_pkg(root, "alpha", "+beta")
        write_pkg(root, "beta")

        result = graph.analyse(root)

        self.assertNotIn("missing-dependency", codes(result["findings"]))

    def test_two_package_cycle_is_detected(self):
        root = make_scratch()
        write_pkg(root, "ping", "+pong")
        write_pkg(root, "pong", "+ping")

        result = graph.analyse(root)

        cycles = [c for c in result["components"] if len(c) > 1]
        self.assertEqual(cycles, [["ping", "pong"]])
        self.assertIn("dependency-cycle", codes(result["findings"]))

        # A cycle must still appear in the build order, as one grouped unit.
        grouped = [u for u in result["order"] if len(u) > 1]
        self.assertEqual(grouped, [["ping", "pong"]])

    def test_self_dependency_is_detected(self):
        root = make_scratch()
        write_pkg(root, "loop", "+loop")

        result = graph.analyse(root)

        self.assertIn("dependency-cycle", codes(result["findings"]))

    def test_dag_has_no_cycles(self):
        root = make_scratch()
        write_pkg(root, "a", "+b +c")
        write_pkg(root, "b", "+c")
        write_pkg(root, "c")

        result = graph.analyse(root)

        self.assertEqual([c for c in result["components"] if len(c) > 1], [])
        self.assertNotIn("dependency-cycle", codes(result["findings"]))

    def test_three_package_cycle_sorts_as_one_unit(self):
        root = make_scratch()
        write_pkg(root, "a", "+b")
        write_pkg(root, "b", "+c")
        write_pkg(root, "c", "+a")

        result = graph.analyse(root)

        cycles = [c for c in result["components"] if len(c) > 1]
        self.assertEqual(cycles, [["a", "b", "c"]])
        self.assertEqual(len(result["order"]), 1)

    def test_negative_self_condition_is_reported(self):
        root = make_scratch()
        write_pkg(root, "ego", "+!PACKAGE_ego:curl")

        result = graph.analyse(root)

        self.assertIn("unsatisfied-condition", codes(result["findings"]))

    def test_positive_condition_on_other_package_is_not_reported(self):
        root = make_scratch()
        write_pkg(root, "other", "+PACKAGE_ego:curl")

        result = graph.analyse(root)

        self.assertNotIn("unsatisfied-condition", codes(result["findings"]))

    def test_duplicate_installable_name_is_shadowed(self):
        root = make_scratch()
        write_pkg(root, "first", "+libc")
        # A second directory claiming the same PKG_NAME.
        write_makefile(root, "second", """\
include $(TOPDIR)/rules.mk
PKG_NAME:=first
PKG_VERSION:=2.0.0
PKG_RELEASE:=1
PKG_LICENSE:=MIT
PKG_MAINTAINER:=Test <test@example.org>
PKGARCH:=all

include $(INCLUDE_DIR)/package.mk

define Package/first
  SECTION:=net
  CATEGORY:=Network
endef
""")

        result = graph.analyse(root)

        shadowed = [f for f in result["findings"] if f.code == "shadowed-name"]
        self.assertEqual(len(shadowed), 1)
        self.assertIn("first", shadowed[0].message)

    def test_luci_package_uses_luci_depends(self):
        root = make_scratch()
        write_makefile(root, "luci-demo", """\
include $(TOPDIR)/rules.mk

LUCI_TITLE:=Demo
LUCI_DEPENDS:=+luci-base +rpcd-mod-ucode
LUCI_PKGARCH:=all

include ../../luci.mk
""")

        result = graph.analyse(root)

        self.assertIn("luci-demo", result["nodes"])
        self.assertEqual(sorted(result["nodes"]["luci-demo"].deps),
                         ["luci-base", "rpcd-mod-ucode"])

    def test_allow_list_file_parses_comments_and_blanks(self):
        root = make_scratch()
        path = root / "allow.txt"
        path.write_text("# comment\n\ncurl  # trailing\nmosdns\n", encoding="utf-8")

        self.assertEqual(graph.load_allow_list(path), {"curl", "mosdns"})

    def test_missing_allow_list_file_is_empty_not_error(self):
        root = make_scratch()

        self.assertEqual(graph.load_allow_list(root / "absent.txt"), set())
        self.assertEqual(graph.load_allow_list(None), set())


class TarjanTests(unittest.TestCase):
    def test_isolated_nodes_are_singletons(self):
        nodes = {
            "a": graph.Node(name="a", directory="a"),
            "b": graph.Node(name="b", directory="b"),
        }

        components = graph.tarjan(nodes)

        self.assertEqual(sorted(components), [["a"], ["b"]])

    def test_deep_chain_does_not_recurse(self):
        # 2000 nodes in a single chain would blow a recursive implementation.
        count = 2000
        nodes = {}
        for i in range(count):
            name = f"n{i:04d}"
            nodes[name] = graph.Node(name=name, directory=name)
            if i + 1 < count:
                nodes[name].deps.append(f"n{i + 1:04d}")

        components = graph.tarjan(nodes)

        self.assertEqual(len(components), count)


if __name__ == "__main__":
    unittest.main()
