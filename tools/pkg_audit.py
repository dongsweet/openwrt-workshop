#!/usr/bin/env python3
"""Inventory and release-hygiene audit for the OpenWrt package feed.

Scans every package directory under ``packages/`` and reports what the package
declares (metadata, subpackages, dependencies, LuCI menu/ACL assets), what it
would actually install, and where the source tree disagrees with the metadata.

Two output formats are produced:

    reports/pkg-audit.json   machine readable, one record per package
    reports/pkg-audit.md     human readable tables and findings

The parser handles the two Makefile dialects used in this repository:

* plain ``$(eval $(call BuildPackage,<name>))`` packages, and
* LuCI packages that ``include .../luci.mk`` and rely on its convention of
  auto-installing ``root/`` / ``htdocs/`` trees when no ``install`` block is
  defined.

Usage:
    python3 tools/pkg_audit.py [--packages-dir DIR] [--out-dir DIR]
"""

from __future__ import annotations

import argparse
import fnmatch
import json
import os
import re
import sys
from dataclasses import dataclass, field, asdict
from pathlib import Path

# --------------------------------------------------------------------------
# Tunables
# --------------------------------------------------------------------------

#: Files larger than this are reported as suspicious payloads in source trees.
LARGE_FILE_BYTES = 512 * 1024

#: Directories never descended into while collecting a package tree.
SKIP_DIR_NAMES = {".git", "__pycache__", ".pytest_cache", ".vscode", ".idea"}

#: Extensions treated as opaque binaries: not secret-scanned, but size-audited.
BINARY_SUFFIXES = {
    ".apk", ".ipk", ".dat", ".db", ".sqlite", ".sqlite3", ".pyc",
    ".png", ".jpg", ".jpeg", ".gif", ".webp", ".ico", ".gz", ".xz",
    ".zip", ".tar", ".so", ".o", ".a", ".bin", ".pem", ".key", ".p12",
}

#: Top-level directories whose contents are shipped to the router.
INSTALL_TREES = {"files", "root", "htdocs", "luasrc", "src", "lua", "ucode"}

#: Files at package root that are legitimately not installed.
REPO_ONLY_NAMES = {
    "Makefile", "README.md", "README", "CHANGELOG", "LICENSE", "COPYING",
    "PATENTS", "NOTICE", ".gitignore", ".gitattributes",
}

#: Non-shipped top-level directories (docs, tests, tooling, build output).
REPO_ONLY_DIRS = {
    "tests", "docs", "tools", "scripts", "dist", "po", "patches",
    ".agents", "contrib", "examples",
}

#: (code, compiled pattern, severity). A credential only counts as a finding when
#: the assigned value is a literal; shell expansions and format placeholders are
#: ignored to keep the report free of false positives.
SECRET_PATTERNS = [
    ("private-key", re.compile(r"-----BEGIN (?:RSA |EC |OPENSSH |PGP )?PRIVATE KEY-----"), "error"),
    ("aws-access-key", re.compile(r"\bAKIA[0-9A-Z]{16}\b"), "warn"),
    ("generic-credential", re.compile(
        r"(?i)\b(?:api[_-]?key|secret[_-]?key|access[_-]?token|auth[_-]?token|"
        r"password|passwd|passphrase)\b\s*[:=]\s*['\"]([^'\"\s]{8,})['\"]"), "warn"),
    ("proxy-uri", re.compile(
        r"\b((?:vmess|vless|trojan|ss|ssr|hysteria2?|tuic)://[A-Za-z0-9+/=@:._-]{16,})"), "info"),
]

#: Values matching these are placeholders, not credentials.
PLACEHOLDER_VALUE = re.compile(r"(\$|\{\{|%s|<|>|example|changeme|placeholder|fake|dummy)", re.I)
PLACEHOLDER_HOST = re.compile(r"(?:example\.(?:com|net|org)|localhost|127\.0\.0\.1|::1|test\.)", re.I)

#: Paths where literal sample URIs are expected and therefore not worth reporting.
FIXTURE_HINTS = ("/tests/", "/docs/", "/fixtures/", "/examples/")

#: Makefile assignment, tolerating both ``:=`` and ``=``.
RE_ASSIGN = re.compile(r"^\s*([A-Za-z_][A-Za-z0-9_]*)\s*(?::=|\?=|=)\s*(.*?)\s*$")
RE_DEFINE = re.compile(r"^define\s+Package/([A-Za-z0-9._+@-]+)(?:/([A-Za-z0-9._-]+))?\s*$")
RE_ENDEF = re.compile(r"^endef\s*$")
RE_BUILDPKG = re.compile(r"\$\(eval\s+\$\(call\s+BuildPackage\s*,\s*([^)]+?)\s*\)\)")
RE_INSTALL_SRC = re.compile(r"^\s*\$\(INSTALL_[A-Z_]+\)\s+(\S+)")
RE_VAR_REF = re.compile(r"\$[({]([A-Za-z_][A-Za-z0-9_]*)[)}]")

#: A dependency condition in ``+SYMBOL:pkg`` form, where SYMBOL is a config
#: symbol such as ``PACKAGE_foo`` or ``!TARGET_x86``, never a package name.
RE_CONFIG_SYMBOL = re.compile(r"^!?(?:PACKAGE_[A-Za-z0-9_]+|[A-Z][A-Z0-9_]*)$")


# --------------------------------------------------------------------------
# Data model
# --------------------------------------------------------------------------

@dataclass
class Finding:
    severity: str          # "error" | "warn" | "info"
    code: str              # short stable identifier
    package: str
    message: str
    path: str = ""
    line: int = 0


@dataclass
class Subpackage:
    name: str
    section: str = ""
    category: str = ""
    submenu: str = ""
    title: str = ""
    depends: list[str] = field(default_factory=list)


@dataclass
class Package:
    directory: str
    makefile: str = ""
    name: str = ""
    version: str = ""
    release: str = ""
    license: str = ""
    maintainer: str = ""
    pkgarch: str = ""
    luci: bool = False
    auto_install: bool = False
    subpackages: list[Subpackage] = field(default_factory=list)
    deps: list[str] = field(default_factory=list)
    conffiles: list[str] = field(default_factory=list)
    install_refs: list[str] = field(default_factory=list)
    missing_install_refs: list[str] = field(default_factory=list)
    orphan_files: list[str] = field(default_factory=list)
    large_files: list[str] = field(default_factory=list)
    file_count: int = 0
    total_bytes: int = 0
    license_files: list[str] = field(default_factory=list)
    menu_files: list[str] = field(default_factory=list)
    acl_files: list[str] = field(default_factory=list)
    menu_entries: list[dict] = field(default_factory=list)
    init_scripts: list[str] = field(default_factory=list)
    web_views: list[str] = field(default_factory=list)
    hooks: dict[str, bool] = field(default_factory=dict)

    @property
    def display(self) -> str:
        return self.name or self.directory

    @property
    def version_string(self) -> str:
        if not self.version:
            return "?"
        return f"{self.version}-r{self.release}" if self.release else self.version


# --------------------------------------------------------------------------
# Parsing
# --------------------------------------------------------------------------

def expand(value: str, variables: dict[str, str]) -> str:
    """Resolve ``$(VAR)`` / ``${VAR}`` references one level deep."""
    for _ in range(8):
        new = RE_VAR_REF.sub(lambda m: variables.get(m.group(1), m.group(0)), value)
        if new == value:
            break
        value = new
    return value


def split_depends(raw: str) -> list[str]:
    """Extract package names from a ``DEPENDS``/``LUCI_DEPENDS`` value.

    OpenWrt spells a conditional dependency as ``+SYMBOL:pkg``, where the part
    before the colon is a config symbol (``PACKAGE_foo``, ``!TARGET_x86``) and
    the part after it is the package that becomes a dependency. Anything that
    does not look like a config symbol is kept as a plain package name.
    """
    out: list[str] = []
    for token in raw.split():
        token = token.strip()
        if not token.startswith("+"):
            continue
        token = token[1:]
        if not token:
            continue
        name = token
        if ":" in token:
            prefix, _, rest = token.partition(":")
            name = rest if (rest and RE_CONFIG_SYMBOL.match(prefix)) else prefix
        if name and name not in out:
            out.append(name)
    return out


def parse_makefile(path: Path) -> dict:
    """Extract assignments, Package blocks and BuildPackage calls."""
    text = path.read_text(encoding="utf-8", errors="replace")
    lines = text.splitlines()

    variables: dict[str, str] = {}
    blocks: list[dict] = []           # define Package/<name>[/<section>] ... endef
    buildpackages: list[str] = []
    includes_luci_mk = False

    current: dict | None = None
    for lineno, line in enumerate(lines, 1):
        if "luci.mk" in line and "include" in line:
            includes_luci_mk = True

        # ``define Package/$(PKG_NAME)/install`` is idiomatic in LuCI packages,
        # so the header has to be expanded before it can be matched.
        if current is None and line.lstrip().startswith("define "):
            line = RE_VAR_REF.sub(lambda m: variables.get(m.group(1), m.group(0)), line)

        m = RE_DEFINE.match(line)
        if m:
            current = {"subpackage": m.group(1), "section": m.group(2), "line": lineno, "body": []}
            continue
        if current is not None:
            if RE_ENDEF.match(line):
                blocks.append(current)
                current = None
            else:
                current["body"].append(line)
            continue

        for bp in RE_BUILDPKG.finditer(line):
            buildpackages.append(bp.group(1).strip())

        m = RE_ASSIGN.match(line)
        if m and not line.lstrip().startswith("#"):
            variables[m.group(1)] = m.group(2)

    # A LuCI package with no explicit install block is installed by luci.mk.
    has_install = any(b["section"] == "install" for b in blocks)
    expand_vars = {k: expand(v, variables) for k, v in variables.items()}
    buildpackages = [expand_vars.get(name, name) for name in buildpackages]

    return {
        "variables": expand_vars,
        "blocks": blocks,
        "buildpackages": buildpackages,
        "luci": includes_luci_mk,
        "auto_install": includes_luci_mk and not has_install,
        "lines": lines,
    }


def parse_subpackages(parsed: dict) -> list[Subpackage]:
    """Group ``Package/<name>/*`` blocks into subpackage records.

    LuCI packages normally declare their metadata through ``LUCI_TITLE`` /
    ``LUCI_DEPENDS``, and luci.mk turns those into the single subpackage, so the
    two dialects are reconciled here: an explicit ``Package/<name>`` block wins,
    but any field it omits is inherited from the LUCI_* variables.
    """
    out: dict[str, Subpackage] = {}
    for block in parsed["blocks"]:
        sub = out.setdefault(block["subpackage"], Subpackage(name=block["subpackage"]))
        if block["section"] is None:
            for line in block["body"]:
                m = RE_ASSIGN.match(line)
                if not m:
                    continue
                key, value = m.group(1), m.group(2)
                if key == "SECTION":
                    sub.section = value
                elif key == "CATEGORY":
                    sub.category = value
                elif key == "SUBMENU":
                    sub.submenu = value
                elif key == "TITLE":
                    sub.title = value
                elif key == "DEPENDS":
                    sub.depends = split_depends(value)

    vars_ = parsed["variables"]
    luci_name = vars_.get("LUCI_NAME") or vars_.get("PKG_NAME") or ""
    if luci_name:
        synthetic = out.setdefault(luci_name, Subpackage(name=luci_name))
        if not synthetic.depends:
            synthetic.depends = split_depends(vars_.get("LUCI_DEPENDS", ""))
        if not synthetic.title:
            synthetic.title = vars_.get("LUCI_TITLE", "")
        if parsed["luci"]:
            synthetic.section = synthetic.section or "luci"
            synthetic.category = synthetic.category or "LuCI"

    return [out[key] for key in sorted(out)]


def parse_install_refs(parsed: dict) -> tuple[list[str], list[str]]:
    """Return (all referenced source paths, paths that look like build outputs)."""
    refs: list[str] = []
    for block in parsed["blocks"]:
        if block["section"] != "install":
            continue
        for line in block["body"]:
            m = RE_INSTALL_SRC.match(line)
            if not m:
                continue
            src = m.group(1)
            if src.startswith("./"):
                refs.append(src[2:])
    return refs, []


# --------------------------------------------------------------------------
# Tree collection and checks
# --------------------------------------------------------------------------

def collect_files(pkgdir: Path) -> list[tuple[str, int]]:
    files: list[tuple[str, int]] = []
    for root, dirs, names in os.walk(pkgdir):
        dirs[:] = [d for d in dirs if d not in SKIP_DIR_NAMES]
        for name in names:
            full = Path(root) / name
            try:
                size = full.stat().st_size
            except OSError:
                continue
            rel = full.relative_to(pkgdir).as_posix()
            files.append((rel, size))
    return sorted(files)


def glob_match(rel: str, pattern: str) -> bool:
    """Shell-style match where ``*`` stays inside one path segment.

    ``fnmatch`` lets ``*`` swallow ``/``, which would make ``view/*.js`` also
    match ``view/deep/file.js``. OpenWrt install rules use shell globs, so the
    segment-aware comparison is the faithful one.
    """
    rel_parts = rel.split("/")
    pat_parts = pattern.rstrip("/").split("/")
    if len(rel_parts) != len(pat_parts):
        return False
    return all(fnmatch.fnmatchcase(part, pat) for part, pat in zip(rel_parts, pat_parts))


def matches_any(rel: str, patterns: list[str]) -> bool:
    """True when the concrete path ``rel`` matches one of the glob ``patterns``."""
    for pattern in patterns:
        pattern = pattern.rstrip("/")
        if glob_match(rel, pattern):
            return True
        if rel.startswith(pattern + "/"):   # pattern names a directory
            return True
    return False


def ref_satisfied(ref: str, rels: list[str]) -> bool:
    """True when an install rule's source operand resolves to something real."""
    return any(matches_any(rel, [ref]) for rel in rels)


def load_json(path: Path) -> tuple[dict | list | None, str]:
    try:
        return json.loads(path.read_text(encoding="utf-8", errors="replace")), ""
    except UnicodeDecodeError as exc:
        return None, f"not UTF-8: {exc}"
    except json.JSONDecodeError as exc:
        return None, f"invalid JSON at line {exc.lineno}: {exc.msg}"


def scan_secrets(pkgdir: Path, files: list[tuple[str, int]]) -> list[Finding]:
    findings: list[Finding] = []
    for rel, size in files:
        if Path(rel).suffix.lower() in BINARY_SUFFIXES:
            continue
        if size > 2 * 1024 * 1024:
            continue
        try:
            text = (pkgdir / rel).read_text(encoding="utf-8", errors="replace")
        except OSError:
            continue
        posix = f"/{rel}"
        in_fixture = any(hint in posix for hint in FIXTURE_HINTS)
        for kind, pattern, severity in SECRET_PATTERNS:
            for match in pattern.finditer(text):
                literal = match.group(1) if match.groups() else match.group(0)
                if kind == "generic-credential" and PLACEHOLDER_VALUE.search(literal):
                    continue
                if kind == "proxy-uri":
                    host = match.group(1).split("@")[-1]
                    if PLACEHOLDER_HOST.search(host) or in_fixture:
                        continue
                line = text.count("\n", 0, match.start()) + 1
                findings.append(Finding(
                    severity, f"secret-{kind}", pkgdir.name,
                    f"possible {kind} in {rel} (line {line}); confirm it is not a real credential",
                    rel, line,
                ))
                break
    return findings


def audit_package(pkgdir: Path) -> tuple[Package, list[Finding]]:
    pkg = Package(directory=pkgdir.name)
    findings: list[Finding] = []

    def add(severity: str, code: str, message: str, path: str = "", line: int = 0) -> None:
        findings.append(Finding(severity, code, pkg.display, message, path, line))

    makefile = pkgdir / "Makefile"
    if not makefile.exists():
        add("error", "no-makefile", "package directory has no Makefile")
        return pkg, findings

    parsed = parse_makefile(makefile)
    pkg.makefile = "Makefile"
    variables = parsed["variables"]
    pkg.name = variables.get("PKG_NAME") or variables.get("LUCI_NAME") or pkgdir.name
    pkg.version = variables.get("PKG_VERSION", "")
    pkg.release = variables.get("PKG_RELEASE", "")
    pkg.license = variables.get("PKG_LICENSE", "")
    pkg.maintainer = variables.get("PKG_MAINTAINER", "")
    pkg.pkgarch = variables.get("PKGARCH") or variables.get("LUCI_PKGARCH", "")
    pkg.luci = parsed["luci"]
    pkg.auto_install = parsed["auto_install"]
    pkg.subpackages = parse_subpackages(parsed)

    if not pkg.subpackages:
        add("error", "no-subpackage", "no Package/ block, BuildPackage call, or PKG_NAME found")

    # Dependencies: union over subpackages.
    seen: list[str] = []
    for sub in pkg.subpackages:
        for dep in sub.depends:
            if dep not in seen:
                seen.append(dep)
    pkg.deps = seen

    # Install hooks and conffiles.
    for block in parsed["blocks"]:
        if block["section"] in {"install", "postinst", "prerm", "preinst", "postrm", "conffiles"}:
            pkg.hooks[block["section"]] = True
        if block["section"] == "conffiles":
            for line in block["body"]:
                line = line.strip()
                if line.startswith("/"):
                    pkg.conffiles.append(line)

    refs, _ = parse_install_refs(parsed)
    pkg.install_refs = refs

    files = collect_files(pkgdir)
    pkg.file_count = len(files)
    pkg.total_bytes = sum(size for _, size in files)
    rels = [rel for rel, _ in files]

    # --- metadata checks -------------------------------------------------
    if not pkg.version:
        add("warn", "missing-version", "no PKG_VERSION in Makefile", "Makefile")
    if not pkg.release:
        add("warn", "missing-release", "no PKG_RELEASE in Makefile", "Makefile")
    if not pkg.license:
        add("warn", "missing-license", "no PKG_LICENSE in Makefile", "Makefile")
    if not pkg.maintainer:
        add("warn", "missing-maintainer", "no PKG_MAINTAINER in Makefile", "Makefile")
    elif pkg.maintainer.lower() in {"local", "root", "admin", "me", "user"}:
        add("info", "placeholder-maintainer",
            f"PKG_MAINTAINER is a placeholder value ({pkg.maintainer!r})", "Makefile")
    if not pkg.pkgarch:
        add("warn", "missing-pkgarch", "no PKGARCH/LUCI_PKGARCH in Makefile", "Makefile")

    # --- license text ----------------------------------------------------
    pkg.license_files = [rel for rel in rels
                         if Path(rel).name.upper().startswith(("LICENSE", "COPYING"))]
    if pkg.license and not pkg.license_files:
        add("warn", "license-text-missing",
            f"PKG_LICENSE is {pkg.license} but no LICENSE/COPYING file ships with the source")

    # --- install reference integrity -------------------------------------
    for ref in refs:
        if not ref_satisfied(ref, rels):
            pkg.missing_install_refs.append(ref)
            add("error", "install-path-missing",
                f"install rule references ./{ref} which does not exist", ref)

    # --- conffiles integrity ---------------------------------------------
    for conf in pkg.conffiles:
        candidates = [conf.lstrip("/"), f"root{conf}", f"files{conf}", f"files/root{conf}"]
        if not any(c in rels for c in candidates):
            add("error", "conffile-source-missing",
                f"conffiles lists {conf} but no matching source file exists", conf)

    # A UCI config file that is installed but not listed in conffiles is
    # silently replaced on upgrade, which is the classic LuCI packaging bug.
    declared = {c.rstrip("/") for c in pkg.conffiles}
    for rel in rels:
        marker = "/etc/config/"
        if marker not in f"/{rel}":
            continue
        shipped = "/etc/config/" + rel.split(marker, 1)[1]
        if shipped in declared:
            continue
        if pkg.auto_install or matches_any(rel, refs) or (rel.startswith("files/") and rel in rels):
            add("warn", "config-not-conffile",
                f"ships {shipped} but declares no conffiles entry; an upgrade will "
                f"overwrite the user's configuration", rel)

    # --- orphan detection -------------------------------------------------
    for rel in rels:
        top = rel.split("/")[0]
        if rel in REPO_ONLY_NAMES or top in REPO_ONLY_DIRS:
            continue
        if top not in INSTALL_TREES:
            continue
        if matches_any(rel, refs):
            continue
        if pkg.auto_install:
            # luci.mk installs root/ and htdocs/ wholesale.
            continue
        pkg.orphan_files.append(rel)
    if pkg.orphan_files:
        add("warn", "orphan-files",
            f"{len(pkg.orphan_files)} file(s) under shipped trees are never installed: "
            + ", ".join(pkg.orphan_files[:6])
            + (" ..." if len(pkg.orphan_files) > 6 else ""))

    # --- stray top-level files -------------------------------------------
    strays = [rel for rel in rels
              if "/" not in rel and rel not in REPO_ONLY_NAMES and not rel.startswith(".")]
    if strays:
        add("info", "stray-files",
            f"{len(strays)} top-level file(s) that are neither installed nor standard "
            f"package metadata: " + ", ".join(strays))

    # --- LuCI assets ------------------------------------------------------
    pkg.menu_files = [rel for rel in rels if "/luci/menu.d/" in f"/{rel}"]
    pkg.acl_files = [rel for rel in rels if "/rpcd/acl.d/" in f"/{rel}"]
    pkg.web_views = [rel for rel in rels if "/luci-static/resources/view/" in f"/{rel}"]
    pkg.init_scripts = [rel for rel in rels if "/init.d/" in f"/{rel}"]

    for rel in pkg.menu_files:
        data, err = load_json(pkgdir / rel)
        if err:
            add("error", "menu-json-invalid", f"menu.d file is not valid JSON: {err}", rel)
            continue
        if not isinstance(data, dict):
            add("error", "menu-json-shape", "menu.d must be a JSON object", rel)
            continue
        for path, entry in data.items():
            if not isinstance(entry, dict):
                add("warn", "menu-entry-shape", f"menu entry {path} is not an object", rel)
                continue
            action = entry.get("action", {})
            view = action.get("path") if isinstance(action, dict) else None
            dep_acl = (entry.get("depends") or {}).get("acl") or []
            pkg.menu_entries.append({"path": path, "view": view, "acl": dep_acl})
            if action.get("type") == "view" and view:
                suffix = f"/view/{view}.js"
                if not any(rel.endswith(suffix) for rel in pkg.web_views):
                    add("warn", "menu-view-missing",
                        f"menu entry {path} points at view {view!r} but no {view}.js ships", rel)
            if dep_acl and pkg.acl_files:
                declared = set()
                for acl_rel in pkg.acl_files:
                    data_acl, err_acl = load_json(pkgdir / acl_rel)
                    if not err_acl and isinstance(data_acl, dict):
                        declared.update(data_acl.keys())
                for acl_name in dep_acl:
                    if declared and acl_name not in declared:
                        add("warn", "menu-acl-undeclared",
                            f"menu entry {path} requires ACL {acl_name!r} "
                            f"but acl.d declares {sorted(declared)}", rel)

    for rel in pkg.acl_files:
        data, err = load_json(pkgdir / rel)
        if err:
            add("error", "acl-json-invalid", f"acl.d file is not valid JSON: {err}", rel)
            continue
        if isinstance(data, dict):
            for acl_name, body in data.items():
                if not isinstance(body, dict):
                    continue
                if not body.get("read") and not body.get("write"):
                    add("info", "acl-empty", f"ACL {acl_name!r} grants nothing", rel)

    if pkg.luci and not pkg.menu_files:
        add("warn", "luci-no-menu", "LuCI package ships no menu.d entry, so it is unreachable in the UI")

    # --- payload size ------------------------------------------------------
    for rel, size in files:
        if size >= LARGE_FILE_BYTES:
            pkg.large_files.append(f"{rel} ({size / 1048576:.1f} MiB)")
    if pkg.large_files:
        add("warn", "large-payload",
            "large binary payload(s) in the source tree: " + ", ".join(pkg.large_files))

    if any(rel.split("/")[0] == "dist" for rel in rels):
        add("info", "dist-in-tree",
            "package ships a dist/ directory of build artifacts; keep it out of the feed")

    # --- secrets ------------------------------------------------------------
    findings.extend(scan_secrets(pkgdir, files))

    return pkg, findings


# --------------------------------------------------------------------------
# Reporting
# --------------------------------------------------------------------------

SEVERITY_ORDER = {"error": 0, "warn": 1, "info": 2}


def human_bytes(value: int) -> str:
    for unit in ("B", "KiB", "MiB", "GiB"):
        if value < 1024 or unit == "GiB":
            return f"{value:.0f} {unit}" if unit == "B" else f"{value:.1f} {unit}"
        value /= 1024.0
    return f"{value:.1f} GiB"


def render_markdown(packages: list[Package], findings: list[Finding], root: Path) -> str:
    counts = {sev: sum(1 for f in findings if f.severity == sev) for sev in SEVERITY_ORDER}
    out: list[str] = []
    w = out.append

    w("# OpenWrt package feed audit")
    w("")
    w(f"Generated by `tools/pkg_audit.py` from `{root.as_posix()}`.")
    w("")
    w(f"**{len(packages)} package source directorie(s), "
      f"{sum(len(p.subpackages) for p in packages)} installable package(s), "
      f"{sum(p.file_count for p in packages)} files, "
      f"{human_bytes(sum(p.total_bytes for p in packages))} on disk.**")
    w("")
    w(f"Findings: **{counts['error']} error**, **{counts['warn']} warning**, "
      f"**{counts['info']} info**.")
    w("")

    w("## Packages")
    w("")
    w("| Directory | Packages | Version | Arch | License | Files | Size |")
    w("| --- | --- | --- | --- | --- | ---: | ---: |")
    for pkg in packages:
        subs = "<br>".join(f"`{s.name}`" for s in pkg.subpackages) or "-"
        w(f"| `{pkg.directory}` | {subs} | {pkg.version_string} | "
          f"`{pkg.pkgarch or '-'}` | {pkg.license or '-'} | {pkg.file_count} | "
          f"{human_bytes(pkg.total_bytes)} |")
    w("")

    w("## Declared dependencies")
    w("")
    for pkg in packages:
        w(f"### `{pkg.display}`")
        w("")
        for sub in pkg.subpackages:
            deps = ", ".join(f"`{d}`" for d in sub.depends) or "(none declared)"
            meta = " / ".join(x for x in (sub.category, sub.submenu, sub.section) if x)
            w(f"- `{sub.name}`" + (f" — {meta}" if meta else ""))
            w(f"  - depends: {deps}")
        w(f"  - conffiles: " + (", ".join(f"`{c}`" for c in pkg.conffiles) or "(none)"))
        w(f"  - hooks: " + (", ".join(sorted(pkg.hooks)) or "(none)"))
        w("")

    w("## LuCI surface")
    w("")
    w("| Package | Menu entries | ACL files | View files | init.d scripts |")
    w("| --- | ---: | ---: | ---: | ---: |")
    for pkg in packages:
        w(f"| `{pkg.display}` | {len(pkg.menu_entries)} | {len(pkg.acl_files)} | "
          f"{len(pkg.web_views)} | {len(pkg.init_scripts)} |")
    w("")

    w("## Findings")
    w("")
    if not findings:
        w("No findings.")
        w("")
    for severity in ("error", "warn", "info"):
        group = [f for f in findings if f.severity == severity]
        if not group:
            continue
        w(f"### {severity.capitalize()} ({len(group)})")
        w("")
        w("| Package | Code | Detail | Location |")
        w("| --- | --- | --- | --- |")
        for f in sorted(group, key=lambda x: (x.package, x.code)):
            loc = f.path or "-"
            if f.line:
                loc = f"{loc}:{f.line}"
            w(f"| `{f.package}` | `{f.code}` | {f.message} | {loc} |")
        w("")

    return "\n".join(out) + "\n"


def main(argv: list[str] | None = None) -> int:
    here = Path(__file__).resolve().parent.parent
    parser = argparse.ArgumentParser(description="Audit OpenWrt package sources.")
    parser.add_argument("--packages-dir", type=Path, default=here / "packages")
    parser.add_argument("--out-dir", type=Path, default=here / "reports")
    parser.add_argument("--quiet", action="store_true", help="only print the summary line")
    args = parser.parse_args(argv)

    if not args.packages_dir.is_dir():
        print(f"error: {args.packages_dir} is not a directory", file=sys.stderr)
        return 2

    dirs = sorted(p for p in args.packages_dir.iterdir()
                  if p.is_dir() and not p.name.startswith("."))
    packages: list[Package] = []
    findings: list[Finding] = []
    for pkgdir in dirs:
        pkg, found = audit_package(pkgdir)
        packages.append(pkg)
        findings.extend(found)

    args.out_dir.mkdir(parents=True, exist_ok=True)
    payload = {
        "root": str(args.packages_dir.resolve().as_posix()),
        "packages": [asdict(p) for p in packages],
        "findings": [asdict(f) for f in findings],
        "summary": {
            "packages": len(packages),
            "installable": sum(len(p.subpackages) for p in packages),
            "files": sum(p.file_count for p in packages),
            "bytes": sum(p.total_bytes for p in packages),
            "error": sum(1 for f in findings if f.severity == "error"),
            "warn": sum(1 for f in findings if f.severity == "warn"),
            "info": sum(1 for f in findings if f.severity == "info"),
        },
    }
    (args.out_dir / "pkg-audit.json").write_text(
        json.dumps(payload, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    (args.out_dir / "pkg-audit.md").write_text(
        render_markdown(packages, findings, args.packages_dir), encoding="utf-8")

    summary = payload["summary"]
    if not args.quiet:
        for pkg in packages:
            subs = ", ".join(s.name for s in pkg.subpackages) or "?"
            print(f"{pkg.directory:28} {subs:34} {pkg.version_string:10} "
                  f"{human_bytes(pkg.total_bytes):>10}")
    print(f"audited {summary['packages']} directorie(s): "
          f"{summary['error']} error, {summary['warn']} warn, {summary['info']} info")
    print(f"wrote {args.out_dir / 'pkg-audit.json'} and {args.out_dir / 'pkg-audit.md'}")
    return 1 if summary["error"] else 0


if __name__ == "__main__":
    raise SystemExit(main())
