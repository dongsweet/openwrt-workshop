#!/usr/bin/env python3
"""Dependency graph analysis for the packages in this feed.

``pkg_audit.py`` answers "is each package internally consistent?"; this tool
answers the next question: "do the packages make sense *together*?"

It reuses the audit's Makefile parser, builds a directed graph whose nodes are
installable package names (``PKG_NAME``, ``BuildPackage`` arguments and
``define Package/<name>`` blocks), and reports four classes of problem:

``missing-dependency``
    A dependency that no package in this feed provides and that is also not in
    the allow-list of packages the OpenWrt base system is expected to supply.
    Intra-feed dependencies are resolved locally, so a package that depends on
    ``v2rayb`` is satisfied by this repository, not flagged.

``dependency-cycle``
    A strongly connected component with more than one node, or a self-loop.
    OpenWrt's build system will not fail on this, but the resulting install
    order is arbitrary and the runtime dependency is unsatisfiable in practice.

``unsatisfied-condition``
    A conditional dependency such as ``+!PACKAGE_foo:bar`` whose config symbol
    can never fire alongside the package itself. Only the self-referential
    ``PACKAGE_<self>`` case is checked, because that is decidable without the
    build configuration.

``shadowed-name``
    Two different directories provide the same installable name, which makes
    the winner depend on feed order.

Outputs, mirroring the audit:

    reports/dep-graph.json   nodes, edges, components, findings
    reports/dep-graph.md     tables plus an ASCII rendering of the graph

The tool also prints a build order: a topological sort with cycles collapsed
into single units, which is a usable ``make`` sequence for a hand-built feed.

Usage:
    python3 tools/dep_graph.py [--packages-dir DIR] [--out-dir DIR] [--quiet]
"""

from __future__ import annotations

import argparse
import json
import sys
from dataclasses import dataclass, field, asdict
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import pkg_audit as audit  # noqa: E402

#: Packages the base OpenWrt system (or the always-present toolchain) supplies.
#: A dependency in this set is not required to live in this feed.
BASE_SYSTEM_PACKAGES = {
    # C library / core runtime shipped in every image.
    "libc", "libgcc", "librt", "libpthread", "libdl", "libssp",
    # BusyBox applets and the base filesystem.
    "busybox", "base-files", "libubox", "libubus", "ubus", "ubusd",
    "libblobmsg-json", "libjson-c", "jsonfilter", "jshn", "libubox20240126",
    # Networking primitives that LuCI and services expect to exist.
    "firewall4", "nftables", "kmod-nf-nat", "iptables", "dnsmasq",
    "libopenssl", "ca-bundle", "ca-certificates", "zoneinfo-core",
    # LuCI front end: modules depend on these without shipping them.
    "luci-base", "luci-mod-admin-full", "luci-theme-bootstrap",
    "luci-compat", "luci-lib-base", "luci-lib-ip", "luci-lib-jsonc",
    "luci-lib-nixio", "luci-lib-uqr", "rpcd", "rpcd-mod-file",
    "rpcd-mod-iwinfo", "rpcd-mod-luci", "rpcd-mod-rpcsys",
    # Common system utilities referenced by init scripts.
    "procd", "procd-ujail", "ubox", "logd", "ubusd", "netifd",
}

#: Dependency names that are really virtual feature flags in OpenWrt.
VIRTUAL_PACKAGES = {"+libc", "libc", "libpthread"}


# --------------------------------------------------------------------------
# Data model
# --------------------------------------------------------------------------

@dataclass
class Node:
    """One installable package name."""

    name: str
    directory: str
    version: str = ""
    luci: bool = False
    local: bool = True           # provided by this feed
    deps: list[str] = field(default_factory=list)
    dependents: list[str] = field(default_factory=list)


@dataclass
class Edge:
    source: str
    target: str
    conditional: str = ""        # config symbol guarding the dependency
    negative: bool = False       # ``!SYMBOL`` form


@dataclass
class Finding:
    severity: str                # "error" | "warn" | "info"
    code: str
    package: str
    message: str


# --------------------------------------------------------------------------
# Graph construction
# --------------------------------------------------------------------------

def split_conditional(raw: str) -> list[tuple[str, str, bool]]:
    """Expand a ``DEPENDS`` value into ``(package, symbol, negative)`` triples.

    This mirrors ``pkg_audit.split_depends`` but keeps the config symbol, which
    the audit throws away because it only needs the package name.
    """
    out: list[tuple[str, str, bool]] = []
    for token in raw.split():
        token = token.strip()
        if not token.startswith("+"):
            continue
        token = token[1:]
        if not token:
            continue
        symbol, negative, name = "", False, token
        if ":" in token:
            prefix, _, rest = token.partition(":")
            if rest and audit.RE_CONFIG_SYMBOL.match(prefix):
                symbol = prefix
                negative = prefix.startswith("!")
                name = rest
            else:
                name = prefix
        if name:
            out.append((name, symbol, negative))
    return out


def load_packages(packages_dir: Path) -> tuple[dict[str, Node], list[Edge], list[Finding]]:
    """Parse every package directory and turn it into nodes and edges."""

    findings: list[Finding] = []
    nodes: dict[str, Node] = {}
    edges: list[Edge] = []
    provided_by: dict[str, list[str]] = {}

    dirs = sorted(p for p in packages_dir.iterdir()
                  if p.is_dir() and not p.name.startswith("."))

    for pkgdir in dirs:
        makefile = pkgdir / "Makefile"
        if not makefile.exists():
            continue
        parsed = audit.parse_makefile(makefile)
        variables = parsed["variables"]
        version = variables.get("PKG_VERSION", "")
        luci = parsed["luci"]

        names: list[str] = []
        fallback = variables.get("PKG_NAME") or variables.get("LUCI_NAME") or pkgdir.name
        # BuildPackage targets are the authoritative installable names for
        # plain packages; LuCI packages usually have none and rely on PKG_NAME.
        for candidate in list(parsed["buildpackages"]) + [fallback]:
            if candidate and candidate not in names:
                names.append(candidate)

        for sub in audit.parse_subpackages(parsed):
            if sub.name not in names:
                names.append(sub.name)

        # Dependencies are attributed per installable name, not per directory:
        # a feed commonly ships several subpackages from one directory, and
        # sharing the union across them invents edges (and self-dependencies).
        raw_by_name: dict[str, list[str]] = {}
        for block in parsed["blocks"]:
            if block["section"] is not None:
                continue
            raw_by_name.setdefault(block["subpackage"], [])
            for line in block["body"]:
                m = audit.RE_ASSIGN.match(line)
                if m and m.group(1) == "DEPENDS":
                    raw_by_name[block["subpackage"]].append(m.group(2))

        # luci.mk turns LUCI_DEPENDS into the dependencies of the LuCI package.
        # A LuCI package usually has no PKG_NAME and no Package/ block, so the
        # directory name is the installable name in that case.
        luci_name = variables.get("LUCI_NAME") or variables.get("PKG_NAME") or fallback
        raw_by_name.setdefault(luci_name, [])
        if variables.get("LUCI_DEPENDS"):
            raw_by_name[luci_name].append(variables["LUCI_DEPENDS"])

        for name in names:
            provided_by.setdefault(name, []).append(pkgdir.name)
            if name in nodes:
                # Second directory claiming the same name: keep the first node
                # but retain the evidence for the shadowed-name finding.
                continue
            nodes[name] = Node(name=name, directory=pkgdir.name,
                               version=version, luci=luci)

        # Any name with no explicit DEPENDS block simply has no outgoing edges.
        for source, raws in raw_by_name.items():
            if source not in nodes:
                continue
            for raw in raws:
                for dep, symbol, negative in split_conditional(raw):
                    edges.append(Edge(source=source, target=dep,
                                      conditional=symbol, negative=negative))

    # De-duplicate while preserving order: a shared DEPENDS across subpackages
    # legitimately repeats.
    seen: set[tuple[str, str, str, bool]] = set()
    unique: list[Edge] = []
    for edge in edges:
        key = (edge.source, edge.target, edge.conditional, edge.negative)
        if key in seen:
            continue
        seen.add(key)
        unique.append(edge)
    edges = unique

    for name, dirs_with_name in provided_by.items():
        if len(dirs_with_name) > 1:
            findings.append(Finding(
                "error", "shadowed-name", name,
                f"installable name is provided by {len(dirs_with_name)} directories: "
                + ", ".join(dirs_with_name)))

    for edge in edges:
        nodes[edge.source].deps.append(edge.target)
        if edge.target in nodes:
            nodes[edge.target].dependents.append(edge.source)

    return nodes, edges, findings


def load_allow_list(path: Path | None) -> set[str]:
    """Read extra externally-supplied package names, one per line.

    A feed legitimately depends on third-party packages that OpenWrt's own
    ``feeds/packages`` tree provides (``curl``, ``ucode``, ``mosdns``). Listing
    them keeps the audit signal on genuinely unknown names instead of drowning
    it in expected externals. ``#`` starts a comment; a missing file is not an
    error, because the allow-list is an optional refinement.
    """
    if path is None or not path.exists():
        return set()
    out: set[str] = set()
    for line in path.read_text(encoding="utf-8", errors="replace").splitlines():
        name = line.split("#", 1)[0].strip()
        if name:
            out.add(name)
    return out


def resolve(nodes: dict[str, Node],
            allow: set[str] | None = None) -> tuple[list[Finding], list[str]]:
    """Check every dependency against the feed and the external allow-lists."""

    allowed = BASE_SYSTEM_PACKAGES | VIRTUAL_PACKAGES | (allow or set())
    findings: list[Finding] = []
    external: set[str] = set()
    for node in nodes.values():
        for dep in node.deps:
            if dep in nodes:
                continue
            external.add(dep)
            if dep in allowed:
                continue
            findings.append(Finding(
                "warn", "missing-dependency", node.name,
                f"depends on {dep!r}, which no package in this feed provides and "
                f"which is not in the base-system allow-list or "
                f"tools/external-packages.txt"))
    return findings, sorted(external)


# --------------------------------------------------------------------------
# Graph algorithms
# --------------------------------------------------------------------------

def tarjan(nodes: dict[str, Node]) -> list[list[str]]:
    """Strongly connected components, iterative to survive deep graphs."""

    index: dict[str, int] = {}
    low: dict[str, int] = {}
    on_stack: dict[str, bool] = {}
    stack: list[str] = []
    components: list[list[str]] = []
    counter = 0

    for root in sorted(nodes):
        if root in index:
            continue
        work: list[tuple[str, int]] = [(root, 0)]
        while work:
            name, child_i = work[-1]
            if child_i == 0:
                index[name] = low[name] = counter
                counter += 1
                stack.append(name)
                on_stack[name] = True

            children = nodes[name].deps
            descended = False
            while child_i < len(children):
                child = children[child_i]
                child_i += 1
                if child not in nodes:
                    continue          # external dependency: no node to visit
                if child not in index:
                    work[-1] = (name, child_i)
                    work.append((child, 0))
                    descended = True
                    break
                if on_stack.get(child):
                    low[name] = min(low[name], index[child])

            if descended:
                continue

            work.pop()
            if work:
                parent = work[-1][0]
                low[parent] = min(low[parent], low[name])
            if low[name] == index[name]:
                component: list[str] = []
                while True:
                    item = stack.pop()
                    on_stack[item] = False
                    component.append(item)
                    if item == name:
                        break
                components.append(sorted(component))

    return components


def build_order(nodes: dict[str, Node], components: list[list[str]]) -> list[list[str]]:
    """Collapse SCCs and topologically sort the resulting units.

    Dependencies come first: a package appears after everything it needs. Each
    returned unit is a list because a cycle has to be built as a group.
    """

    unit_of: dict[str, int] = {}
    for i, component in enumerate(components):
        for name in component:
            unit_of[name] = i

    unit_deps: dict[int, set[int]] = {i: set() for i in range(len(components))}
    for name, node in nodes.items():
        for dep in node.deps:
            if dep not in unit_of:
                continue
            src, dst = unit_of[name], unit_of[dep]
            if src != dst:
                unit_deps[src].add(dst)

    pending = {i: set(d) for i, d in unit_deps.items()}
    order: list[list[str]] = []
    emitted: set[int] = set()
    while len(order) < len(components):
        ready = sorted(i for i in pending if i not in emitted and not pending[i])
        if not ready:
            # Should not happen after SCC collapse; emit the rest to stay total.
            ready = sorted(i for i in pending if i not in emitted)[:1]
        for i in ready:
            emitted.add(i)
            order.append(components[i])
        for i in pending:
            pending[i] -= emitted
    return order


# --------------------------------------------------------------------------
# Rendering
# --------------------------------------------------------------------------

def render_markdown(nodes: dict[str, Node], components: list[list[str]],
                    order: list[list[str]], external: list[str],
                    findings: list[Finding], root: Path,
                    allow: set[str] | None = None) -> str:
    allowed = BASE_SYSTEM_PACKAGES | VIRTUAL_PACKAGES | (allow or set())
    out: list[str] = []
    w = out.append

    w("# Package dependency graph")
    w("")
    w(f"Source: `{root.as_posix()}`")
    w("")
    internal = sorted(external)
    w(f"- Installable names: **{len(nodes)}**")
    w(f"- Internal dependency edges: **{sum(len(n.deps) for n in nodes.values())}**")
    w(f"- External dependencies: **{len(internal)}**")
    w(f"- Cycles: **{sum(1 for c in components if len(c) > 1)}**")
    w(f"- Findings: **{len(findings)}**")
    w("")

    w("## Build order")
    w("")
    w("Dependencies first. A bracketed group must be built together because the")
    w("packages in it depend on each other.")
    w("")
    for i, unit in enumerate(order, 1):
        if len(unit) == 1:
            w(f"{i}. `{unit[0]}`")
        else:
            w(f"{i}. [cycle] " + ", ".join(f"`{n}`" for n in unit))
    w("")

    w("## Packages")
    w("")
    w("| Package | Directory | Version | Depends on |")
    w("| --- | --- | --- | --- |")
    for name in sorted(nodes):
        node = nodes[name]
        deps = ", ".join(f"`{d}`" for d in sorted(node.deps)) or "-"
        w(f"| `{name}` | `{node.directory}` | {node.version or '?'} | {deps} |")
    w("")

    if external:
        known = [e for e in external if e in allowed]
        unknown = [e for e in external if e not in allowed]
        w("## External dependencies")
        w("")
        if known:
            w("### Expected")
            w("")
            w("Provided by the base system or listed in `tools/external-packages.txt`.")
            w("")
            for dep in known:
                users = sorted(n for n in nodes if dep in nodes[n].deps)
                w(f"- `{dep}` — used by {', '.join(f'`{u}`' for u in users)}")
            w("")
        if unknown:
            w("### Unknown")
            w("")
            w("No package here or in the allow-lists provides these. Either the")
            w("dependency name is wrong or the package is missing from the feed.")
            w("")
            for dep in unknown:
                users = sorted(n for n in nodes if dep in nodes[n].deps)
                w(f"- `{dep}` — used by {', '.join(f'`{u}`' for u in users)}")
            w("")

    if findings:
        w("## Findings")
        w("")
        w("| Severity | Package | Code | Message |")
        w("| --- | --- | --- | --- |")
        for f in sorted(findings, key=lambda x: (x.severity, x.package, x.code)):
            w(f"| {f.severity} | `{f.package}` | `{f.code}` | {f.message} |")
        w("")

    return "\n".join(out) + "\n"


def render_ascii(nodes: dict[str, Node]) -> str:
    """A compact adjacency listing, easier to scan than a table."""

    lines: list[str] = []
    for name in sorted(nodes):
        node = nodes[name]
        if not node.deps:
            continue
        lines.append(f"{name}")
        for i, dep in enumerate(sorted(node.deps)):
            # Plain ASCII: the box-drawing characters do not survive a Windows
            # console code page, and this listing is meant for terminals.
            branch = "`-" if i == len(node.deps) - 1 else "+-"
            marker = "" if dep in nodes else "  (external)"
            lines.append(f"   {branch} {dep}{marker}")
    return "\n".join(lines)


# --------------------------------------------------------------------------
# Entry point
# --------------------------------------------------------------------------

def analyse(packages_dir: Path, allow: set[str] | None = None) -> dict:
    nodes, edges, findings = load_packages(packages_dir)
    more, external = resolve(nodes, allow)
    findings.extend(more)

    for node in nodes.values():
        if node.name in node.deps:
            findings.append(Finding("error", "dependency-cycle", node.name,
                                    "package depends on itself"))

    components = tarjan(nodes)
    for component in components:
        if len(component) > 1:
            findings.append(Finding(
                "error", "dependency-cycle", component[0],
                "mutual dependency between " + ", ".join(component)))

    for edge in edges:
        if not edge.conditional or not edge.negative:
            continue
        if edge.conditional.lstrip("!") == f"PACKAGE_{edge.source}":
            findings.append(Finding(
                "warn", "unsatisfied-condition", edge.source,
                f"depends on {edge.target!r} only when {edge.conditional} is set, "
                f"which is never true for the package itself"))

    order = build_order(nodes, components)
    return {
        "nodes": nodes,
        "edges": edges,
        "findings": findings,
        "external": external,
        "components": components,
        "order": order,
    }


def main(argv: list[str] | None = None) -> int:
    here = Path(__file__).resolve().parent.parent
    parser = argparse.ArgumentParser(
        description="Build and check the package dependency graph.")
    parser.add_argument("--packages-dir", type=Path, default=here / "packages")
    parser.add_argument("--out-dir", type=Path, default=here / "reports")
    parser.add_argument("--allow-list", type=Path,
                        default=here / "tools" / "external-packages.txt",
                        help="extra externally-supplied package names")
    parser.add_argument("--quiet", action="store_true", help="only print the summary")
    args = parser.parse_args(argv)

    if not args.packages_dir.is_dir():
        print(f"error: {args.packages_dir} is not a directory", file=sys.stderr)
        return 2

    result = analyse(args.packages_dir, load_allow_list(args.allow_list))
    nodes = result["nodes"]
    findings = result["findings"]
    errors = sum(1 for f in findings if f.severity == "error")
    warns = sum(1 for f in findings if f.severity == "warn")

    args.out_dir.mkdir(parents=True, exist_ok=True)
    payload = {
        "root": args.packages_dir.resolve().as_posix(),
        "nodes": [asdict(n) for n in nodes.values()],
        "edges": [asdict(e) for e in result["edges"]],
        "cycles": [c for c in result["components"] if len(c) > 1],
        "build_order": result["order"],
        "external": result["external"],
        "findings": [asdict(f) for f in findings],
        "summary": {
            "packages": len(nodes),
            "edges": sum(len(n.deps) for n in nodes.values()),
            "external": len(result["external"]),
            "cycles": sum(1 for c in result["components"] if len(c) > 1),
            "error": errors,
            "warn": warns,
        },
    }
    (args.out_dir / "dep-graph.json").write_text(
        json.dumps(payload, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    (args.out_dir / "dep-graph.md").write_text(
        render_markdown(nodes, result["components"], result["order"],
                        result["external"], findings, args.packages_dir,
                        load_allow_list(args.allow_list)),
        encoding="utf-8")

    if not args.quiet:
        print(render_ascii(nodes))
        print()
        for i, unit in enumerate(result["order"], 1):
            label = unit[0] if len(unit) == 1 else "[cycle] " + ", ".join(unit)
            print(f"{i:2}. {label}")

    summary = payload["summary"]
    print(f"graph: {summary['packages']} node(s), {summary['edges']} edge(s), "
          f"{summary['cycles']} cycle(s), {summary['error']} error, "
          f"{summary['warn']} warn")
    print(f"wrote {args.out_dir / 'dep-graph.json'} and {args.out_dir / 'dep-graph.md'}")
    return 1 if errors else 0


if __name__ == "__main__":
    raise SystemExit(main())
