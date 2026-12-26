"""Aggregate P1689 JSON dependency files emitted by clang-scan-deps.

Modes:
  - `exports`: Write a cc_meta exports JSON file (merging optional forwarded
    exports JSON files and deviation module exports).
  - `imports`: Write a cc_meta module imports JSON file for a target's sources
    and module interfaces.
"""

import argparse
import json


def _dedupe_preserve_order(items: list[str]) -> list[str]:
    seen: set[str] = set()
    result: list[str] = []
    for item in items:
        if item not in seen:
            seen.add(item)
            result.append(item)
    return result


def _read_p1689_file(file_path: str) -> tuple[list[str], list[str], list[dict]]:
    """Read a P1689 JSON (.ddi) file emitted by clang-scan-deps -format=p1689."""
    with open(file_path, "r", encoding="utf-8") as f:
        data = json.load(f)

    provides: list[str] = []
    requires: list[str] = []
    entries: list[dict] = []

    for rule in data.get("rules", []):
        rule_provides = rule.get("provides", [])
        rule_requires = rule.get("requires", [])

        mod_name = None
        is_interface = False
        source_path = None
        for p in rule_provides:
            logical_name = p.get("logical-name")
            if not logical_name:
                continue
            source_path = p.get("source-path", source_path)
            if p.get("is-interface", False):
                provides.append(logical_name)
                mod_name = logical_name
                is_interface = True
            elif mod_name is None:
                mod_name = logical_name

        file_imports: list[str] = []
        for r in rule_requires:
            # Skip header unit imports (identified by source-path without a named module).
            logical_name = r.get("logical-name")
            if not logical_name:
                continue
            file_imports.append(logical_name)
            requires.append(logical_name)

        entries.append(
            {
                "source_file": source_path or rule.get("primary-output", file_path),
                "module": mod_name,
                "is_interface": is_interface,
                "imports": _dedupe_preserve_order(file_imports),
            }
        )

    return provides, requires, entries


def _run_exports_mode(args: argparse.Namespace) -> None:
    module_exports: list[str] = list(args.deviation_module_export or [])
    header_exports: list[str] = list(args.header_export or [])

    for fwd_path in args.forward_exports or []:
        with open(fwd_path, "r", encoding="utf-8") as f:
            fwd_data = json.load(f)
        if not isinstance(fwd_data, list):
            fwd_data = [fwd_data]
        for entry in fwd_data:
            module_exports.extend(entry.get("module_exports", []))

    for ddi_path in args.files:
        provides, _, _ = _read_p1689_file(ddi_path)
        module_exports.extend(provides)

    output = [
        {
            "alwaysused": args.alwaysused,
            "exports": _dedupe_preserve_order(header_exports),
            "module_exports": _dedupe_preserve_order(module_exports),
            "target": args.target,
        }
    ]
    with open(args.output, "w", encoding="utf-8") as f:
        json.dump(output, f, indent=2)


def _run_imports_mode(args: argparse.Namespace) -> None:
    all_imports: list[str] = []
    file_entries: list[dict] = []

    for ddi_path in args.files:
        _, requires, entries = _read_p1689_file(ddi_path)
        all_imports.extend(requires)
        file_entries.extend(entries)

    output = {
        "target": args.target,
        "module_imports": _dedupe_preserve_order(all_imports),
        "files": file_entries,
    }
    with open(args.output, "w", encoding="utf-8") as f:
        json.dump(output, f, indent=2)


def main() -> None:
    parser = argparse.ArgumentParser(
        prog="ScanCppModules",
        description="Aggregate P1689 module dependency JSON files from clang-scan-deps.",
    )
    parser.add_argument(
        "--mode",
        choices=["exports", "imports"],
        required=True,
        help="Whether to emit target module exports or module imports JSON.",
    )
    parser.add_argument("--output", required=True, help="Output JSON file path.")
    parser.add_argument("--target", required=True, help="Qualified Bazel target label.")
    parser.add_argument(
        "--alwaysused",
        action="store_true",
        help="Mark target as alwaysused (exports mode).",
    )
    parser.add_argument(
        "--header-export",
        action="append",
        help="Public header include path to include in exports JSON (exports mode).",
    )
    parser.add_argument(
        "--deviation-module-export",
        action="append",
        help="Module export specified via deviation (exports mode).",
    )
    parser.add_argument(
        "--forward-exports",
        action="append",
        help="Dependency exports JSON file to forward module_exports from (exports mode).",
    )
    parser.add_argument("files", nargs="*", help="P1689 JSON (.ddi) files to aggregate.")
    args = parser.parse_args()

    if args.mode == "exports":
        _run_exports_mode(args)
    else:
        _run_imports_mode(args)


if __name__ == "__main__":
    main()
