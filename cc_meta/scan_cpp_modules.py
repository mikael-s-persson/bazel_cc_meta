"""Lightweight C++20 module declaration and import scanner.

Scans C++ source and module interface files for:
  - Module interface declarations (`export module foo;` / `export module foo:bar;`)
  - Module implementation declarations (`module foo;` / `module foo:bar;`)
  - Named module imports (`import foo;` / `export import foo;`)
  - Partition imports (`import :bar;` / `export import :bar;`), resolved using the
    translation unit's primary module name.

Modes:
  - `exports`: Write a cc_meta exports JSON file (merging optional forwarded
    exports JSON files and deviation module exports).
  - `imports`: Write a cc_meta module imports JSON file for a target's sources
    and module interfaces.
"""

import argparse
import json
import re

# Strip C++ comments and string/char literals while preserving newlines.
# Order matters: raw strings before normal strings, comments before literals.
_TOKEN_RE = re.compile(
    r"//[^\n]*"  # line comment
    r"|/\*[\s\S]*?\*/"  # block comment
    r'|R"([^()\s\\]*)\([\s\S]*?\)\1"'  # raw string literal
    r'|"(?:\\.|[^"\\\n])*"'  # string literal
    r"|'(?:\\.|[^'\\\n])*'",  # char literal
)

# Preprocessor directive line (handles backslash line continuations).
_PREPROC_RE = re.compile(r"^[ \t]*#(?:[^\n\\]|\\\n)*", re.MULTILINE)

# Module name: identifiers separated by dots, optionally followed by :partition.
_MOD_NAME = r"[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)*"
_MOD_FULL = rf"(?:{_MOD_NAME}(?::{_MOD_NAME})?)"
_MOD_PART = rf"(?::{_MOD_NAME})"

# `export module name;` or `module name;` (with optional attributes before `;`).
_MODULE_DECL_RE = re.compile(
    rf"(?P<export>\bexport\s+)?\bmodule\s+(?P<name>{_MOD_FULL})\s*(?:\[\[[\s\S]*?\]\])?\s*;"
)

# `export import name;` or `import name;` or `import :part;` (skipping header units <...>, "...").
_IMPORT_DECL_RE = re.compile(
    rf"(?:^|[;{{}}])\s*(?P<export>\bexport\s+)?\bimport\s+(?P<name>{_MOD_FULL}|{_MOD_PART})\s*(?:\[\[[\s\S]*?\]\])?\s*;",
    re.MULTILINE,
)


def _strip_comments_and_strings(source: str) -> str:
    def _replace(match: re.Match) -> str:
        text = match.group(0)
        if text.startswith(("//", "/*")):
            # Preserve newlines so line-anchored regexes still work.
            return "\n" * text.count("\n")
        # Replace string/char literals with a neutral placeholder.
        return '""'

    stripped = _TOKEN_RE.sub(_replace, source)
    # Remove preprocessor directive lines (e.g. #include, #define).
    stripped = _PREPROC_RE.sub("", stripped)
    return stripped


def scan_file(file_path: str) -> dict:
    """Scan a single C++ source or module interface file."""
    with open(file_path, "r", encoding="utf-8", errors="replace") as f:
        raw = f.read()

    cleaned = _strip_comments_and_strings(raw)

    provided_module: str | None = None
    is_interface = False
    primary_module: str | None = None
    imports: list[str] = []
    seen_imports: set[str] = set()

    decl_match = _MODULE_DECL_RE.search(cleaned)
    if decl_match:
        name = decl_match.group("name")
        # Ignore `module :private;` (private module fragment).
        if not name.startswith(":"):
            primary_module = name.split(":", 1)[0]
            if decl_match.group("export"):
                provided_module = name
                is_interface = True
            else:
                # Non-partition implementation unit (`module foo;`) implicitly
                # imports the primary module interface `foo`.
                if ":" not in name and name not in seen_imports:
                    imports.append(name)
                    seen_imports.add(name)

    for imp_match in _IMPORT_DECL_RE.finditer(cleaned):
        imp_name = imp_match.group("name")
        if imp_name.startswith(":"):
            if primary_module:
                resolved = f"{primary_module}{imp_name}"
            else:
                resolved = imp_name
        else:
            resolved = imp_name
        if resolved not in seen_imports:
            imports.append(resolved)
            seen_imports.add(resolved)

    return {
        "source_file": file_path,
        "module": provided_module,
        "is_interface": is_interface,
        "imports": imports,
    }


def _dedupe_preserve_order(items: list[str]) -> list[str]:
    seen: set[str] = set()
    result: list[str] = []
    for item in items:
        if item not in seen:
            seen.add(item)
            result.append(item)
    return result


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

    for file_path in args.files:
        info = scan_file(file_path)
        if info["is_interface"] and info["module"]:
            module_exports.append(info["module"])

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

    for file_path in args.files:
        info = scan_file(file_path)
        file_entries.append(info)
        all_imports.extend(info["imports"])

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
        description="Scan C++20 module interfaces and sources for module exports and imports.",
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
    parser.add_argument("files", nargs="*", help="Source / module interface files to scan.")
    args = parser.parse_args()

    if args.mode == "exports":
        _run_exports_mode(args)
    else:
        _run_imports_mode(args)


if __name__ == "__main__":
    main()
