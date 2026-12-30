"""Some aspects for the cc_meta extraction"""

load("@bazel_skylib//lib:collections.bzl", "collections")
load("@bazel_skylib//lib:paths.bzl", "paths")
load(
    "@rules_cc//cc:action_names.bzl",
    "ASSEMBLE_ACTION_NAME",
    "CPP_COMPILE_ACTION_NAME",
    "CPP_MODULE_DEPS_SCANNING_ACTION_NAME",
    "C_COMPILE_ACTION_NAME",
    "OBJCPP_COMPILE_ACTION_NAME",
    "OBJC_COMPILE_ACTION_NAME",
    "PREPROCESS_ASSEMBLE_ACTION_NAME",
)
load("@rules_cc//cc:defs.bzl", "CcInfo")
load("@rules_cc//cc:find_cc_toolchain.bzl", "find_cpp_toolchain", "use_cc_toolchain")
load("@rules_cc//cc/common:cc_common.bzl", "cc_common")
load("@rules_python//python:defs.bzl", "py_binary")

CcMetaInfo = provider(
    "Metadata information about cc targets.",
    fields = {
        "compile_commands_json": "compile_command.json file",
        "deps_issues_json": "issues with target dependencies",
        "direct_exports": "include paths of public headers",
        "direct_exports_json": "include paths of public headers",
        "direct_imports_json": "direct includes json file",
    },
)

CcMetaDeviationsInfo = provider(
    "Deviations for targets to be treated differently (see make_cc_meta_deviations).",
    fields = {
        "deviations": "Dictionary with structure { target_label: json-string }",
    },
)

def _make_cc_meta_deviations_impl(ctx):
    dealiased_deviations = {}
    for key, values in ctx.attr.deviations.items():
        if hasattr(key, "label"):
            dealiased_deviations.update({key.label: values})
        dealiased_deviations.update({key: values})
    return CcMetaDeviationsInfo(deviations = dealiased_deviations)

_make_cc_meta_deviations = rule(
    implementation = _make_cc_meta_deviations_impl,
    provides = [CcMetaDeviationsInfo],
    attrs = {
        "deviations": attr.label_keyed_string_dict(),
    },
)

# These deviations collect a few shadow dependencies inserted by Bazel.
_CC_META_DEFAULT_DEVIATIONS = {
    Label("@rules_cc//:link_extra_lib"): json.encode(
        {"alwaysused": True, "skip": True},
    ),
    Label("@rules_cc//:empty_lib"): json.encode({"alwaysused": True, "skip": True}),
}

def make_cc_meta_deviations(name, deviations = {}, **kwargs):
    """Make a set of deviations for targets to be treated differently.

    Using this rule, special-cases can be created for various reasons.
    See the "known issues" section of the README.md for examples of when it might be
    necessary to treat certain targets differently.

    The deviations are structured as a dictionary of dictionaries. The top-level
    key is the Label of target to which the deviations should be applied.
    A deviation set is dictionary that can contain a few elements (all optional):

     - "exports": a list of include paths that should be added to the set of include
                  paths that cc_meta discovered for that target. This can be used for
                  false-negatives, unusual include path specifications or deeply-wrapped
                  targets.
     - "module_exports": a list of C++20 module names that should be added to the set
                         of module exports that cc_meta discovered for that target.
     - "alwaysused": a bool to signal that this target should always be considered as
                     used, even if the dependent is not including any of its headers. By
                     default, targets with the attribute "alwayslink = True" will be
                     considered used. In some cases, with wrapped targets for example,
                     it might be required to externally mark additional targets as used.
                     Adding 'alwayslink = True' to a target has the same effect.
     - "forward_exports": a bool to signal that this target should be considered as
                          exporting all of its direct dependencies' exports. Note that
                          this is not recursive, it only forwards direct exports. Applying
                          this rule recursively is fraught with issues, so that option does
                          not exist (sorry).
                          Adding "cc_meta_forward_exports" to a target's 'tags' attribute
                          has the same effect (preferred, if possible).
     - "skip": a bool to signal that this target should not be analyzed. Note, however, that
               the other deviations will still be applied. In other words, listing "exports"
               and setting "skip" to true results that target not being analyzed but having
               that specific set of exports (only). Similarly, in conjunction with
               "forward_exports", the target would have only its direct dependencies' exports.
               Adding "cc_meta_skip" to a target's 'tags' attribute has the same effect
               (preferred, if possible).

    Args:
        name: Unique name for this target.
        deviations: Dictionary containing various targets and how they should be treated.
        **kwargs: General common rule attributes (e.g., visibility).
    """
    json_deviations = {}
    for key, values in deviations.items():
        json_deviations.update({key: json.encode(values)})
    _make_cc_meta_deviations(name = name, deviations = json_deviations, **kwargs)

def _find_cc_meta_deviation(target, deviations):
    # Deviations could be a Target or Label deviation.
    if target in deviations:
        return deviations[target]
    if target.label in deviations:
        return deviations[target.label]
    return None

def _is_external(ctx):
    return ctx.label.workspace_root.startswith("external")

def _match_lists(a_list, b_list):
    # Starlark doesn't seem to have set intersections (?)
    for a in a_list:
        if a in b_list:
            return True
    return False

# List of single arguments (e.g., '-foo', not '-foo foo_value') to take out of compile_commands arguments.
_FILTER_OUT_SINGLE_ARGS_FROM_COMPILE_COMMANDS = ["-fno-canonical-system-headers"]

_FILTER_OUT_SINGLE_ARGS_FROM_INCL_COMPILE_CLANG = [
    "-nostdinc++",
    "-nostdinc",
    "-nostdlibinc",
    "-nobuiltininc",
    "-ibuiltininc",
]
_FILTER_OUT_DOUBLE_ARGS_FROM_INCL_COMPILE_CLANG = [
    "-idirafter",
    "--include-directory-after",
    "-isystem",
    "-isystem-after",
    "-cxx-isystem",
    "-stdlib++-isystem",
]
_IMACROS_DOUBLE_ARGS_FROM_INCL_COMPILE_CLANG = ["--imacros", "-imacros"]

def _filter_args_for_incl_compile_clang(cli_args):
    filtered_args = []
    macros_files = []
    rm_next = False
    macro_next = False
    for arg in cli_args:
        if rm_next:
            rm_next = False
            continue
        if macro_next:
            filtered_args.append(arg)
            macros_files.append(arg)
            macro_next = False
            continue
        if arg in _FILTER_OUT_SINGLE_ARGS_FROM_INCL_COMPILE_CLANG:
            continue
        dbl_arg_found = False
        for cl_arg in _FILTER_OUT_DOUBLE_ARGS_FROM_INCL_COMPILE_CLANG:
            if arg.startswith(cl_arg):
                dbl_arg_found = True
                if len(arg) == len(cl_arg):
                    rm_next = True
                break
        if not dbl_arg_found:
            filtered_args.append(arg)
        for cl_arg in _IMACROS_DOUBLE_ARGS_FROM_INCL_COMPILE_CLANG:
            if arg.startswith(cl_arg):
                dir_arg = arg.removeprefix(cl_arg)
                if not dir_arg:
                    macro_next = True
                    break
                if dir_arg.startswith("="):
                    dir_arg = dir_arg.removeprefix("=")
                macros_files.append(dir_arg)

    return filtered_args, macros_files

# See Bazel's cc_helper.bzl source which lists file extensions used to infer the language used.
# The main differences compared to inferred language by GCC or Clang are:
#  - Bazel treats all headers (.h) as C++ headers (C headers must be C++-compatible)
#  - Bazel doesn't accept sources or headers that are not pre-processed (e.g., .i, .ii).
_CC_SOURCE = ["cc", "cpp", "cxx", "c++", "C", "cu", "cl", "cppmap"]
_CC_MODULE_INTERFACE = ["cppm", "ccm", "cxxm", "c++m", "ixx"]
_C_SOURCE = ["c"]
_OBJC_SOURCE = ["m"]
_OBJCPP_SOURCE = ["mm", "M"]
_CC_HEADER = [
    "h",
    "hh",
    "hpp",
    "ipp",
    "hxx",
    "h++",
    "inc",
    "inl",
    "tlh",
    "tli",
    "H",
    "tcc",
]
_ASSEMBLER_WITH_C_PREPROCESSOR = ["S"]
_ASSEMBLER = ["s", "asm"]

def _lang_spec_to_action(opt):
    result = None
    if opt.startswith("c++") or opt.startswith("gnu++"):
        result = CPP_COMPILE_ACTION_NAME
    elif opt.startswith("c") or opt.startswith("gnu") or opt.startswith("iso"):
        result = C_COMPILE_ACTION_NAME
    elif opt.startswith("objective-c++"):
        result = OBJCPP_COMPILE_ACTION_NAME
    elif opt.startswith("objective-c"):
        result = OBJC_COMPILE_ACTION_NAME
    elif opt.startswith("assembler-with-cpp"):
        result = PREPROCESS_ASSEMBLE_ACTION_NAME
    elif opt.startswith("assembler"):
        result = ASSEMBLE_ACTION_NAME
    return result

def _remove_lang_spec_prefix(opt):
    for p in ["--std=", "-std=", "-x"]:
        if opt.startswith(p):
            return opt.removeprefix(p)
    return None

def _get_action_from_lang_spec(opts):
    expect_lang_spec = False
    result = None
    for opt in opts:
        if expect_lang_spec:
            opt_as_action = _lang_spec_to_action(opt)
            if opt_as_action:
                result = opt_as_action
            expect_lang_spec = False
        if opt in ["--std", "-x"]:
            # Check next opt as language specification.
            expect_lang_spec = True
            continue

        # Maybe opt is a fused language specification (e.g., "-xc++", "-std=gnu99")
        lang_spec = _remove_lang_spec_prefix(opt)
        if lang_spec:
            opt_as_action = _lang_spec_to_action(lang_spec)
            if opt_as_action:
                result = opt_as_action
    return result

def _has_explicit_x_flag(opts):
    for opt in opts:
        if opt == "-x" or opt.startswith("-x"):
            return True
    return False

def _cc_meta_aspect_impl(target, ctx):
    # Declare all the outputs up-top.
    comb_incl_file = ctx.actions.declare_file(
        ctx.rule.attr.name + "_cc_meta_imports.json",
    )
    comb_all_incl_file = ctx.actions.declare_file(
        ctx.rule.attr.name + "_cc_meta_all_imports.json",
    )
    comb_cmd_file = ctx.actions.declare_file(
        ctx.rule.attr.name + "_cc_meta_compile_commands.json",
    )
    deps_issues_file = ctx.actions.declare_file(
        ctx.rule.attr.name + "_cc_meta_deps_issues.json",
    )
    pub_hdrs_file = ctx.actions.declare_file(
        ctx.rule.attr.name + "_cc_meta_exports.json",
    )

    skipped_tags = ctx.attr._skipped_tags

    # This seems to be the most universal target full-name.
    # cc_meta always refers to targets as @@repo//path:name, it only resolves them when hitting buildozer.
    target_qualified_name = "@@{}//{}:{}".format(
        target.label.repo_name,
        target.label.package,
        target.label.name,
    )

    target_deviations = _find_cc_meta_deviation(target, _CC_META_DEFAULT_DEVIATIONS)
    for attr_deviations in ctx.attr._target_deviations:
        if target_deviations:
            break
        target_deviations = _find_cc_meta_deviation(
            target,
            attr_deviations[CcMetaDeviationsInfo].deviations,
        )
    target_deviation_rules = {}
    if target_deviations:
        target_deviation_rules = json.decode(target_deviations)

    # We consider a target as always used if it is marked with 'alwayslink' attribute
    # or if a deviation exists that tells us to do so.
    target_alwaysused = False
    if hasattr(ctx.rule.attr, "alwayslink"):
        target_alwaysused = ctx.rule.attr.alwayslink
    if ("alwaysused" in target_deviation_rules) and target_deviation_rules["alwaysused"]:
        target_alwaysused = True

    # We start the list of exports with whatever deviation exports were given.
    public_header_paths = []
    if "exports" in target_deviation_rules:
        public_header_paths.extend(target_deviation_rules["exports"])

    deviation_module_exports = []
    if "module_exports" in target_deviation_rules:
        deviation_module_exports.extend(target_deviation_rules["module_exports"])

    # Add exports from direct dependencies if this target's deviation tells us to.
    hasfwdtag = (
        hasattr(ctx.rule.attr, "tags") and
        "cc_meta_forward_exports" in ctx.rule.attr.tags
    )
    hasfwddev = (
        "forward_exports" in target_deviation_rules
    ) and target_deviation_rules["forward_exports"]
    forwarded_exports_files = []
    if hasfwdtag or hasfwddev:
        for dep in ctx.rule.attr.deps:
            if not CcMetaInfo in dep:
                continue
            public_header_paths.extend(dep[CcMetaInfo].direct_exports)
            forwarded_exports_files.append(dep[CcMetaInfo].direct_exports_json)

    # Collect C++20 module interface files if the rule defines them.
    module_interface_files = []
    if hasattr(ctx.rule.attr, "module_interfaces"):
        for src in ctx.rule.attr.module_interfaces:
            module_interface_files.extend(src.files.to_list())

    # We will skip targets that have a designated tag or deviation.
    target_should_skip = False
    hasskiptag = hasattr(ctx.rule.attr, "tags") and _match_lists(
        skipped_tags,
        ctx.rule.attr.tags,
    )
    hasskipdev = ("skip" in target_deviation_rules) and target_deviation_rules["skip"]
    target_should_skip = hasskipdev or hasskiptag

    # Assemble the list of expected public header paths used by dependents.

    # In theory, we could be faster and stricter to compute the include paths, but Bazel seems
    # to do some weird things, especially with generated files that make any reconstruction based
    # on hdrs paths and attributes like strip_include_prefix and include_prefix very hard.
    # Instead, we just brute-force to the all possible include paths we could use for each header.
    # Usually, generated header paths might be:
    #  bazel-out/k8-dbg/bin/external/foo_cc_proto~/_virtual_includes/foo_proto/bar/foo.pb.h
    # Somewhere in external_includes or quote_includes, we'll find:
    #  bazel-out/k8-dbg/bin/external/foo_cc_proto~/_virtual_includes/foo_proto
    # But technically "_virtual_includes/foo_proto/bar/foo.pb.h" is also a valid (and very stupid) include path.
    for direct_hdr in (
        target[CcInfo].compilation_context.direct_public_headers +
        target[CcInfo].compilation_context.direct_textual_headers
    ):
        direct_hdr_path_is_virtual = direct_hdr.path.count("/_virtual_includes/") > 0
        hacky_suffixes = []
        if hasattr(ctx.rule.attr, "includes") and not direct_hdr_path_is_virtual:
            for incl_path in ctx.rule.attr.includes:
                hacky_suffixes.append(
                    paths.join(target.label.package, incl_path.lstrip("/")),
                )
            for hacky_suffix in hacky_suffixes:
                if paths.starts_with(direct_hdr.path, hacky_suffix):
                    potential_header_path = paths.relativize(
                        direct_hdr.path,
                        hacky_suffix,
                    )
                    public_header_paths.append(potential_header_path)
        if (
            hasattr(ctx.rule.attr, "strip_include_prefix") and
            not direct_hdr_path_is_virtual
        ):
            hacky_suffixes.append(ctx.rule.attr.strip_include_prefix.lstrip("/"))
        for ext_incl in (
            target[CcInfo].compilation_context.includes.to_list() +
            target[CcInfo].compilation_context.quote_includes.to_list() +
            target[CcInfo].compilation_context.external_includes.to_list() +
            target[CcInfo].compilation_context.system_includes.to_list()
        ):
            if paths.normalize(ext_incl) != "." and not paths.starts_with(
                direct_hdr.path,
                ext_incl,
            ):
                continue
            potential_stems = [ext_incl]
            for hacky_suffix in hacky_suffixes:
                potential_stems.append(paths.join(ext_incl, hacky_suffix))
            if direct_hdr_path_is_virtual:
                potential_stems.append(
                    paths.join(
                        ext_incl,
                        target.label.package,
                        "_virtual_includes",
                        target.label.name,
                    ),
                )
            for potential_stem in potential_stems:
                if paths.normalize(potential_stem) == "." or paths.starts_with(
                    direct_hdr.path,
                    potential_stem,
                ):
                    potential_header_path = paths.relativize(
                        direct_hdr.path,
                        potential_stem,
                    )
                    public_header_paths.append(potential_header_path)

    if not ctx.rule.kind in ["cc_binary", "cc_library", "cc_test"]:
        # We don't really know if these targets can be analysed, and we cannot remove them as 'unused'.
        target_alwaysused = True
        target_should_skip = True

    # The output for a skipped target is essentially just the list of exports, the rest is empty.
    # Skipping means we should not attempt to parse any of its source files, and so, we cannot
    # create a usable compilation command, nor discover what it tries to include.
    if target_should_skip:
        # Logical module names cannot be inferred from module_interface_files without
        # scanning them, which skipped targets opt out of. Use deviation "module_exports"
        # if a skipped target exports C++20 modules.
        ctx.actions.write(
            output = pub_hdrs_file,
            content = json.encode_indent(
                [
                    {
                        "alwaysused": target_alwaysused,
                        "exports": collections.uniq(public_header_paths),
                        "module_exports": collections.uniq(deviation_module_exports),
                        "target": target_qualified_name,
                    },
                ],
                indent = "  ",
            ),
        )
        ctx.actions.write(
            output = comb_incl_file,
            content = json.encode_indent([], indent = "  "),
        )
        ctx.actions.write(
            output = comb_all_incl_file,
            content = json.encode_indent([], indent = "  "),
        )
        ctx.actions.write(
            output = comb_cmd_file,
            content = json.encode_indent([], indent = "  "),
        )
        ctx.actions.write(
            output = deps_issues_file,
            content = json.encode_indent(
                [
                    {
                        "matches": {},
                        "not_found": [],
                        "target": target_qualified_name,
                        "unused": [],
                    },
                ],
                indent = "  ",
            ),
        )
        return [
            OutputGroupInfo(
                cc_meta = depset(
                    [
                        comb_incl_file,
                        comb_all_incl_file,
                        comb_cmd_file,
                        pub_hdrs_file,
                        deps_issues_file,
                    ],
                ),
            ),
            CcMetaInfo(
                direct_imports_json = comb_incl_file,
                compile_commands_json = comb_cmd_file,
                direct_exports = public_header_paths,
                direct_exports_json = pub_hdrs_file,
                deps_issues_json = deps_issues_file,
            ),
        ]

    # Assemble list of buildable files (srcs, module_interfaces, and hdrs)
    buildable_files = []
    module_scannable_files = []

    if hasattr(ctx.rule.attr, "srcs"):
        for src in ctx.rule.attr.srcs:
            src_files = src.files.to_list()
            buildable_files.extend(src_files)
            for sf in src_files:
                if (sf.extension in _CC_SOURCE) or (sf.extension in _CC_MODULE_INTERFACE):
                    module_scannable_files.append(sf)

    if module_interface_files:
        buildable_files.extend(module_interface_files)
        module_scannable_files.extend(module_interface_files)

    # Check if it looks like we have an objective-c[++] library.
    is_target_objc = False
    for f in buildable_files:
        # Any C/C++ source means it's not objective-c[++],
        # any objective-c[++] means that it is, and
        # any other file (header, assembly) could be for either kinds.
        if f.extension in _OBJC_SOURCE or f.extension in _OBJCPP_SOURCE:
            is_target_objc = True
            break
        if (f.extension in _C_SOURCE) or (f.extension in _CC_SOURCE) or (f.extension in _CC_MODULE_INTERFACE):
            is_target_objc = False
            break

    if hasattr(ctx.rule.attr, "hdrs"):
        for src in ctx.rule.attr.hdrs:
            buildable_files.extend(src.files.to_list())

    # Now, we can get serious and find the C++ toolchain
    cc_toolchain = None
    feature_configuration = None
    cc_compiler_path = None
    if buildable_files:
        cc_toolchain = find_cpp_toolchain(ctx)
        feature_configuration = cc_common.configure_features(
            ctx = ctx,
            cc_toolchain = cc_toolchain,
            requested_features = ctx.features,
            unsupported_features = ["module_maps"] + ctx.disabled_features,
        )

    # Merge compilation contexts from implementation_deps so private dependencies'
    # include paths, defines, and headers are available to preprocessing and compile_commands.
    comp_ctx = target[CcInfo].compilation_context
    impl_comp_ctxs = []
    if hasattr(ctx.rule.attr, "implementation_deps"):
        for dep in ctx.rule.attr.implementation_deps:
            if CcInfo in dep:
                impl_comp_ctxs.append(dep[CcInfo].compilation_context)

    all_includes = depset(transitive = [comp_ctx.includes] + [c.includes for c in impl_comp_ctxs])
    all_quote_includes = depset(transitive = [comp_ctx.quote_includes] + [c.quote_includes for c in impl_comp_ctxs])
    all_system_includes = depset(
        transitive = [
            comp_ctx.system_includes,
            comp_ctx.external_includes,
        ] + [c.system_includes for c in impl_comp_ctxs] + [c.external_includes for c in impl_comp_ctxs],
    )
    all_framework_includes = depset(
        transitive = [comp_ctx.framework_includes] + [c.framework_includes for c in impl_comp_ctxs],
    )
    all_defines = depset(
        transitive = [
            comp_ctx.defines,
            comp_ctx.local_defines,
        ] + [c.defines for c in impl_comp_ctxs],
    )
    all_headers = depset(transitive = [comp_ctx.headers] + [c.headers for c in impl_comp_ctxs])

    # Create a json with the different lists of include directories.
    incl_dir_lists_file = None
    if buildable_files:
        strip_dirs = []
        if hasattr(ctx.rule.attr, "strip_include_prefix"):
            if ctx.rule.attr.strip_include_prefix.startswith("/"):
                strip_dirs.append(ctx.rule.attr.strip_include_prefix.lstrip("/"))
            else:
                strip_dirs.append(
                    paths.join(
                        target.label.package,
                        ctx.rule.attr.strip_include_prefix.lstrip("/"),
                    ),
                )
        incl_dir_lists = {
            "builtin_dirs": cc_toolchain.built_in_include_directories,
            "include_dirs": all_includes.to_list(),
            "iquote_dirs": all_quote_includes.to_list(),
            "isystem_dirs": all_system_includes.to_list(),
            "strip_dirs": strip_dirs,
        }
        incl_dir_lists_file = ctx.actions.declare_file(
            ctx.rule.attr.name + "_cc_meta_incl_dir_lists.json",
        )
        ctx.actions.write(
            output = incl_dir_lists_file,
            content = json.encode_indent(incl_dir_lists, indent = "  "),
        )

    # Assemble direct include lists and compile commands for each compilable file.

    incl_files = []
    all_incl_files = []
    dep_sys_imports_files = []
    module_interface_ddi_files = []
    module_scannable_ddi_files = []
    comp_cmd_list = []
    scanner_tool = ""
    if buildable_files and cc_common.action_is_enabled(
        feature_configuration = feature_configuration,
        action_name = CPP_MODULE_DEPS_SCANNING_ACTION_NAME,
    ):
        scanner_tool = cc_common.get_tool_for_action(
            feature_configuration = feature_configuration,
            action_name = CPP_MODULE_DEPS_SCANNING_ACTION_NAME,
        )
    for f in buildable_files:
        # The following bit emulates Bazel's logic to recognize the language of "cc" sources and headers.
        # Worked out from cc_helper.bzl and CcCompilationHelper.java sources of Bazel.
        # In short, Bazel approximately follow GCC's file-extension
        # rules (see https://gcc.gnu.org/onlinedocs/gcc/Overall-Options.html), but restricts to pre-processed
        # C/C++/Objective-C/Objective-C++ sources, and assembly files.
        # Bazel treats headers as being C++ or Objective-C++, even for ".h" headers, which is generally fine
        # because all C headers are C++-compatible in this day and age.
        # Finally, Bazel figures this out on a per-file basis, not for the whole target, except for objective-c[++]
        # headers that are ambiguous with c[++] headers.
        # This feels brittle, but that's how compilers do it.
        # It would be too easy if Bazel would have functions in cc_common that do this.

        # Figure out what compilation options we need.
        is_module_interface = (f in module_interface_files) or (f.extension in _CC_MODULE_INTERFACE)
        user_flags = list(ctx.fragments.cpp.copts)
        rule_flags = []
        rule_flags += ctx.rule.attr.copts
        if (
            (f.extension in _C_SOURCE) or
            (f.extension in _ASSEMBLER) or
            (f.extension in _ASSEMBLER_WITH_C_PREPROCESSOR)
        ):
            user_flags += ctx.fragments.cpp.conlyopts
            rule_flags += ctx.rule.attr.conlyopts
        elif (
            (f.extension in _CC_SOURCE) or
            is_module_interface or
            (f.extension in _CC_HEADER) or
            (f.extension in _OBJCPP_SOURCE)
        ):
            user_flags += ctx.fragments.cpp.cxxopts
            rule_flags += ctx.rule.attr.cxxopts

        if is_target_objc:
            user_flags += ctx.fragments.cpp.objccopts
        if f.extension in _OBJC_SOURCE:
            rule_flags += ctx.rule.attr.conlyopts

        # Specify language explicitly if we have a header without any specific user option.
        action_name = _get_action_from_lang_spec(rule_flags)
        if not action_name:
            action_name = _get_action_from_lang_spec(user_flags)

        # Overwrite action if we have a header, Bazel plus-pluses headers.
        if f.extension in _CC_HEADER:
            if is_target_objc:
                action_name = OBJCPP_COMPILE_ACTION_NAME
                user_flags += ["-x", "objective-c++-header"]
            else:
                action_name = CPP_COMPILE_ACTION_NAME
                user_flags += ["-x", "c++-header"]
        elif is_module_interface and not _has_explicit_x_flag(rule_flags + user_flags):
            action_name = CPP_COMPILE_ACTION_NAME
            user_flags += ["-x", "c++-module"]

        # If all else fails, imply action from file extension.
        if not action_name:
            if f.extension in _C_SOURCE:
                action_name = C_COMPILE_ACTION_NAME
            elif (f.extension in _CC_SOURCE) or is_module_interface:
                action_name = CPP_COMPILE_ACTION_NAME
            elif f.extension in _OBJC_SOURCE:
                action_name = OBJC_COMPILE_ACTION_NAME
            elif f.extension in _OBJCPP_SOURCE:
                action_name = OBJCPP_COMPILE_ACTION_NAME
            elif f.extension in _ASSEMBLER_WITH_C_PREPROCESSOR:
                action_name = PREPROCESS_ASSEMBLE_ACTION_NAME
            elif f.extension in _ASSEMBLER:
                action_name = ASSEMBLE_ACTION_NAME
            else:
                action_name = CPP_COMPILE_ACTION_NAME

        # Find the compiler we need for this type of source.
        cc_compiler_path = cc_common.get_tool_for_action(
            feature_configuration = feature_configuration,
            action_name = action_name,
        )

        if (not _is_external(ctx)) and (f.extension not in _ASSEMBLER):
            # Generate a shallow list of includes, without system includes, which will later be
            # checked against the exports of direct dependencies.

            # Create a temporary file under '<target>_cc_meta/' so it cannot collide with
            # a target output whose name matches a source subdirectory (e.g. a binary named
            # 'hash_maps' with source 'hash_maps/mod.cppm') or with other targets sharing a source.
            if paths.starts_with(f.short_path, target.label.package):
                f_pkg_rel_path = paths.relativize(f.short_path, target.label.package)
            else:
                f_pkg_rel_path = paths.join(
                    target.label.package,
                    "%x" % abs(hash(f.dirname)),
                    f.basename,
                )
            f_meta_path = paths.join(target.label.name + "_cc_meta", f_pkg_rel_path)
            incl_file = ctx.actions.declare_file(f_meta_path + ".cc_meta_includes")
            incl_files.append(incl_file)

            # Remove stdlib flag, just to avoid warning when compiling/pre-processing without standard
            # include directories.
            user_flags_no_stdlib = []
            for fl in user_flags:
                if not fl.startswith("-stdlib"):
                    user_flags_no_stdlib.append(fl)

            # It is much preferred to not go down into standard includes (built-in paths) so we can
            # have a clean list of direct includes. However, GCC will fail on bracket-includes that
            # cannot be resolved to a built-in path (only on some, it looks like it special-cases
            # standard/gnu C headers, not C++ or other system headers). Fortunately, Clang tolerates
            # it and seems to treat all includes uniformly (nice!).
            if cc_toolchain.compiler == "clang":
                user_flags_no_stdlib.append("--no-standard-includes")

            # Invoke the preprocessor (-E) to get includes (-MM) tolerating not finding include (-MG),
            # and without providing any include paths (--no-standard-includes). That should result
            # in a very shallow list of includes, and it seems to be the only reliable way to do it.
            cc_incl_compile_variables = cc_common.create_compile_variables(
                feature_configuration = feature_configuration,
                cc_toolchain = cc_toolchain,
                user_compile_flags = user_flags_no_stdlib +
                                     ["-M", "-MF", incl_file.path, "-E", "-MG"] +
                                     rule_flags,
                source_file = f.path,
                preprocessor_defines = all_defines,
            )
            cc_incl_command_line = cc_common.get_memory_inefficient_command_line(
                feature_configuration = feature_configuration,
                action_name = action_name,
                variables = cc_incl_compile_variables,
            )
            cc_incl_macros_files = []
            if cc_toolchain.compiler == "clang":
                # In some setups (e.g., toolchains_llvm), the built-in include paths are passed
                # explicitly via a combination of "-nostdinc++", "-nostdinc", "-idirafter", "-cxx-isystem"
                # and "-isystem". We need to strip all that out. We must do it here, because those
                # are probably baked into the toolchain implementation.
                (
                    cc_incl_command_line,
                    cc_incl_macros_files,
                ) = _filter_args_for_incl_compile_clang(cc_incl_command_line)
            else:
                _, cc_incl_macros_files = _filter_args_for_incl_compile_clang(
                    cc_incl_command_line,
                )
            cc_incl_env = cc_common.get_environment_variables(
                feature_configuration = feature_configuration,
                action_name = action_name,
                variables = cc_incl_compile_variables,
            )
            get_dir_incl_args = ctx.actions.args()
            get_dir_incl_args.add(cc_compiler_path)
            get_dir_incl_args.add_all(cc_incl_command_line)
            ctx.actions.run(
                mnemonic = "CcGetDirectIncludes",
                executable = ctx.executable._run_suppress_stdout,
                arguments = [get_dir_incl_args],
                env = cc_incl_env,
                inputs = depset([f], transitive = [cc_toolchain.all_files]),
                outputs = [incl_file],
            )

            incl_macros_file = ctx.actions.declare_file(
                f_meta_path + ".cc_meta_macros.json",
            )
            ctx.actions.write(
                output = incl_macros_file,
                content = json.encode_indent(cc_incl_macros_files, indent = "  "),
            )

            # Generate a deep list of includes, with system includes, so that we can produce some
            # compile command for the entire universe of files that clangd/clang-tidy might discover.

            all_incl_file = ctx.actions.declare_file(
                f_meta_path + ".cc_meta_all_includes",
            )
            all_incl_files.append(all_incl_file)

            # Invoke the preprocessor (-E) to get includes (-M), and with all include paths,
            # we expect a huge recursive list of everything that comes into the build.
            cc_all_incl_compile_variables = cc_common.create_compile_variables(
                feature_configuration = feature_configuration,
                cc_toolchain = cc_toolchain,
                user_compile_flags = user_flags +
                                     ["-M", "-MF", all_incl_file.path, "-E", "-MG"] +
                                     rule_flags,
                source_file = f.path,
                include_directories = all_includes,
                quote_include_directories = all_quote_includes,
                system_include_directories = all_system_includes,
                framework_include_directories = all_framework_includes,
                preprocessor_defines = all_defines,
            )
            cc_all_incl_command_line = cc_common.get_memory_inefficient_command_line(
                feature_configuration = feature_configuration,
                action_name = action_name,
                variables = cc_all_incl_compile_variables,
            )
            cc_all_incl_env = cc_common.get_environment_variables(
                feature_configuration = feature_configuration,
                action_name = action_name,
                variables = cc_all_incl_compile_variables,
            )
            get_all_incl_args = ctx.actions.args()
            get_all_incl_args.add(cc_compiler_path)
            get_all_incl_args.add_all(cc_all_incl_command_line)
            ctx.actions.run(
                mnemonic = "CcGetAllIncludes",
                executable = ctx.executable._run_suppress_stdout,
                arguments = [get_all_incl_args],
                env = cc_all_incl_env,
                inputs = depset(
                    [f],
                    transitive = [
                        cc_toolchain.all_files,
                        all_headers,
                    ],
                ),
                outputs = [all_incl_file],
            )

            # Finally, use the artifacts we have obtained, i.e., all include paths,
            # direct includes, and all resolved includes to sort out what we include
            # that should/does come from a dep versus the system (built-in / sysroot).
            dep_sys_imports_file = ctx.actions.declare_file(
                f_meta_path + ".cc_meta_dep_sys_imports.json",
            )
            dep_sys_imports_files.append(dep_sys_imports_file)

            classify_imps_args = ctx.actions.args()
            classify_imps_args.add(incl_dir_lists_file)
            classify_imps_args.add(incl_macros_file)
            classify_imps_args.add(incl_file)
            classify_imps_args.add(all_incl_file)
            classify_imps_args.add(dep_sys_imports_file)
            ctx.actions.run(
                mnemonic = "CcClassifyIncludes",
                executable = ctx.executable._identify_direct_includes,
                arguments = [classify_imps_args],
                inputs = depset(
                    [incl_dir_lists_file, incl_macros_file, incl_file, all_incl_file],
                ),
                outputs = [dep_sys_imports_file],
            )

        # Check if any built-in compiler path is relative, as a proxy for a cross-compilation or hermetic
        # toolchain being used. If there are some relative built-in paths, then the safest thing to do is
        # to explicitely pass the built-in include paths, since the system clangd or whatever is going to
        # need that. If not, prefer to avoid passing them explicitly, it messes with include_next and such
        # shenanigans that standard library headers love to inflict on people.
        # Bazel does something similar, see CppIncludeScanningContextImpl::findAdditionalInputs
        any_rel_path = False
        for d in cc_toolchain.built_in_include_directories:
            if not paths.is_absolute(d):
                any_rel_path = True
                break

        # Make the actual compiler command
        cc_cmd_compile_variables = cc_common.create_compile_variables(
            feature_configuration = feature_configuration,
            cc_toolchain = cc_toolchain,
            user_compile_flags = user_flags + rule_flags,
            source_file = f.path,
            include_directories = all_includes,
            quote_include_directories = all_quote_includes,
            system_include_directories = depset(
                # Include built-in include directories in case of cross-compilation.
                cc_toolchain.built_in_include_directories if any_rel_path else [],
                transitive = [all_system_includes],
            ),
            framework_include_directories = all_framework_includes,
            preprocessor_defines = all_defines,
        )
        cc_cmd_command_line = cc_common.get_memory_inefficient_command_line(
            feature_configuration = feature_configuration,
            action_name = action_name,
            variables = cc_cmd_compile_variables,
        )
        comp_cmd_list.append(
            {
                "arguments": [cc_compiler_path] +
                             [
                                 arg
                                 for arg in cc_cmd_command_line
                                 if arg not in _FILTER_OUT_SINGLE_ARGS_FROM_COMPILE_COMMANDS
                             ],
                "directory": "",  # We'll have to get the workspace root later (see refresh.py script).
                "file": f.path,
            },
        )

        # Scan C++20 module dependencies via the toolchain's c++-module-deps-scanning action
        # (P1689 JSON). Run on module_interfaces even for external targets (to collect
        # module_exports), and on C++ sources for non-external targets (to collect module_imports).
        need_ddi_for_exports = is_module_interface
        need_ddi_for_imports = (not _is_external(ctx)) and ((f in module_scannable_files) or is_module_interface)
        if scanner_tool and (need_ddi_for_exports or need_ddi_for_imports):
            if paths.starts_with(f.short_path, target.label.package):
                f_ddi_rel_path = paths.relativize(f.short_path, target.label.package)
            else:
                f_ddi_rel_path = paths.join(
                    target.label.package,
                    "%x" % abs(hash(f.dirname)),
                    f.basename,
                )
            ddi_file = ctx.actions.declare_file(
                paths.join(target.label.name + "_cc_meta", f_ddi_rel_path + ".cc_meta.ddi"),
            )
            scan_compile_variables = cc_common.create_compile_variables(
                feature_configuration = feature_configuration,
                cc_toolchain = cc_toolchain,
                user_compile_flags = user_flags + rule_flags,
                source_file = f.path,
                output_file = ddi_file.path,
                include_directories = all_includes,
                quote_include_directories = all_quote_includes,
                system_include_directories = all_system_includes,
                framework_include_directories = all_framework_includes,
                preprocessor_defines = all_defines,
            )
            scan_command_line = cc_common.get_memory_inefficient_command_line(
                feature_configuration = feature_configuration,
                action_name = CPP_MODULE_DEPS_SCANNING_ACTION_NAME,
                variables = scan_compile_variables,
            )
            scan_env = cc_common.get_environment_variables(
                feature_configuration = feature_configuration,
                action_name = CPP_MODULE_DEPS_SCANNING_ACTION_NAME,
                variables = scan_compile_variables,
            )
            scan_args = ctx.actions.args()
            scan_args.add_all(scan_command_line)
            ctx.actions.run(
                mnemonic = "CcScanModuleDeps",
                executable = scanner_tool,
                arguments = [scan_args],
                env = scan_env,
                inputs = depset(
                    [f],
                    transitive = [
                        cc_toolchain.all_files,
                        all_headers,
                    ],
                ),
                outputs = [ddi_file],
            )
            if need_ddi_for_exports:
                module_interface_ddi_files.append(ddi_file)
            if need_ddi_for_imports:
                module_scannable_ddi_files.append(ddi_file)

    # Write target exports (aggregating P1689 module exports if present or forwarding).
    if module_interface_ddi_files or forwarded_exports_files:
        scan_mod_exp_args = ctx.actions.args()
        scan_mod_exp_args.add("--mode", "exports")
        scan_mod_exp_args.add("--output", pub_hdrs_file)
        scan_mod_exp_args.add("--target", target_qualified_name)
        if target_alwaysused:
            scan_mod_exp_args.add("--alwaysused")
        scan_mod_exp_args.add_all(
            collections.uniq(public_header_paths),
            before_each = "--header-export",
        )
        scan_mod_exp_args.add_all(
            collections.uniq(deviation_module_exports),
            before_each = "--deviation-module-export",
        )
        scan_mod_exp_args.add_all(
            forwarded_exports_files,
            before_each = "--forward-exports",
        )
        scan_mod_exp_args.add_all(module_interface_ddi_files)
        ctx.actions.run(
            mnemonic = "CcScanModuleExports",
            executable = ctx.executable._scan_cpp_modules,
            arguments = [scan_mod_exp_args],
            inputs = depset(module_interface_ddi_files + forwarded_exports_files),
            outputs = [pub_hdrs_file],
        )
    else:
        # Reached only when no module interfaces were scanned (none present or the
        # toolchain lacks c++-module-deps-scanning), so only deviation module_exports
        # are known.
        ctx.actions.write(
            output = pub_hdrs_file,
            content = json.encode_indent(
                [
                    {
                        "alwaysused": target_alwaysused,
                        "exports": collections.uniq(public_header_paths),
                        "module_exports": collections.uniq(deviation_module_exports),
                        "target": target_qualified_name,
                    },
                ],
                indent = "  ",
            ),
        )

    # This action combines the imports for each source file into one set of imports.
    comb_dir_imports_args = ctx.actions.args()
    comb_dir_imports_args.add_all(dep_sys_imports_files)
    comb_dir_imports_args.add(comb_incl_file)
    comb_dir_imports_args.add(target_qualified_name)
    ctx.actions.run(
        mnemonic = "CcCombineDirectImports",
        executable = ctx.executable._combine_direct_imports,
        arguments = [comb_dir_imports_args],
        inputs = depset(dep_sys_imports_files),
        outputs = [comb_incl_file],
    )

    # This action reads the Makefile outputs with includes listed for each source file into one set of imports.
    comb_incl_lists_args = ctx.actions.args()
    comb_incl_lists_args.add_all(all_incl_files)
    comb_incl_lists_args.add(comb_all_incl_file)
    comb_incl_lists_args.add(target_qualified_name)
    ctx.actions.run(
        mnemonic = "CcCombineIncludesLists",
        executable = ctx.executable._combine_includes_lists,
        arguments = [comb_incl_lists_args],
        inputs = depset(all_incl_files),
        outputs = [comb_all_incl_file],
    )

    # Output combined compiler commands list to json output file.
    ctx.actions.write(
        output = comb_cmd_file,
        content = json.encode_indent(comp_cmd_list, indent = "  "),
    )

    # Aggregate C++20 module imports from P1689 .ddi files.
    mod_imports_file = None
    if (not _is_external(ctx)) and module_scannable_ddi_files:
        mod_imports_file = ctx.actions.declare_file(
            ctx.rule.attr.name + "_cc_meta_module_imports.json",
        )
        scan_mod_imp_args = ctx.actions.args()
        scan_mod_imp_args.add("--mode", "imports")
        scan_mod_imp_args.add("--output", mod_imports_file)
        scan_mod_imp_args.add("--target", target_qualified_name)
        scan_mod_imp_args.add_all(module_scannable_ddi_files)
        ctx.actions.run(
            mnemonic = "CcScanModuleImports",
            executable = ctx.executable._scan_cpp_modules,
            arguments = [scan_mod_imp_args],
            inputs = depset(module_scannable_ddi_files),
            outputs = [mod_imports_file],
        )

    # Now, we can eagerly inspect the imports and exports to detect dependency issues.
    # We do this here because we have all the information propagated and cached by Bazel,
    # if we did this later (e.g., in a bazel run) we'd have to stupidly go through everything.

    if _is_external(ctx):
        # Pretend that external targets have no imports, no deps, no issues.
        # We can't fix them if they have issues anyways.
        ctx.actions.write(
            output = deps_issues_file,
            content = json.encode_indent(
                [
                    {
                        "matches": {},
                        "module_matches": {},
                        "module_not_found": [],
                        "not_found": [],
                        "target": target_qualified_name,
                        "unused": [],
                    },
                ],
                indent = "  ",
            ),
        )
    elif ("forward_exports" in target_deviation_rules) and target_deviation_rules["forward_exports"]:
        # If this target forwards its exports it will find itself for all its includes,
        # so that will make all its deps appear unused, so we just remove them.
        # We should still detect 'not_found' includes, so we still need to run the checker.
        check_dir_exports_args = ctx.actions.args()
        check_inputs = [pub_hdrs_file, comb_incl_file]
        if mod_imports_file:
            check_dir_exports_args.add("--module-imports", mod_imports_file)
            check_inputs.append(mod_imports_file)
        check_dir_exports_args.add(pub_hdrs_file)
        check_dir_exports_args.add(comb_incl_file)
        check_dir_exports_args.add(deps_issues_file)
        ctx.actions.run(
            mnemonic = "CcCheckDirectDepsExports",
            executable = ctx.executable._check_direct_deps_exports,
            arguments = [check_dir_exports_args],
            inputs = depset(check_inputs),
            outputs = [deps_issues_file],
        )
    else:
        # Check for dependency issues.
        # Gather the list of exports files from CcMetaInfo of direct dependencies
        # (both public deps and private implementation_deps).
        all_direct_deps = list(ctx.rule.attr.deps)
        if hasattr(ctx.rule.attr, "implementation_deps"):
            all_direct_deps.extend(ctx.rule.attr.implementation_deps)
        deps_direct_exports = []
        for dep in all_direct_deps:
            if not CcMetaInfo in dep:
                continue
            deps_direct_exports.append(dep[CcMetaInfo].direct_exports_json)

        # Check includes against exports from target itself and its direct dependencies.
        check_dir_exports_args = ctx.actions.args()
        check_inputs = deps_direct_exports + [pub_hdrs_file, comb_incl_file]
        if mod_imports_file:
            check_dir_exports_args.add("--module-imports", mod_imports_file)
            check_inputs.append(mod_imports_file)
        check_dir_exports_args.add_all(deps_direct_exports)
        check_dir_exports_args.add(pub_hdrs_file)
        check_dir_exports_args.add(comb_incl_file)
        check_dir_exports_args.add(deps_issues_file)
        ctx.actions.run(
            mnemonic = "CcCheckDirectDepsExports",
            executable = ctx.executable._check_direct_deps_exports,
            arguments = [check_dir_exports_args],
            inputs = depset(check_inputs),
            outputs = [deps_issues_file],
        )

    return [
        OutputGroupInfo(
            cc_meta = depset(
                [
                    comb_incl_file,
                    comb_all_incl_file,
                    comb_cmd_file,
                    pub_hdrs_file,
                    deps_issues_file,
                ],
            ),
        ),
        CcMetaInfo(
            direct_imports_json = comb_incl_file,
            compile_commands_json = comb_cmd_file,
            direct_exports = public_header_paths,
            direct_exports_json = pub_hdrs_file,
            deps_issues_json = deps_issues_file,
        ),
    ]

_CC_META_DEFAULT_SKIPPED_TAGS = ["cc_meta_skip"]

def cc_meta_aspect_factory(deviations = [], skipped_tags = []):
    """
    Create a C++ metadata aspect to gather information about C++ sources.

    Use the factory in a `.bzl` file to instantiate an aspect:
    ```starlark
    load("@bazel_cc_meta//cc_meta:cc_meta.bzl", "cc_meta_aspect_factory")

    your_cc_meta_aspect = cc_meta_aspect_factory(<aspect_options>)
    ```

    Args:
        deviations: List of targets created by make_cc_meta_deviations.
        skipped_tags: List of string tags to skip.
    """
    return aspect(
        implementation = _cc_meta_aspect_impl,
        attr_aspects = ["deps", "implementation_deps"],
        required_providers = [CcInfo],
        provides = [OutputGroupInfo, CcMetaInfo],
        fragments = ["cpp"],
        toolchains = use_cc_toolchain(),
        attrs = {
            "_check_direct_deps_exports": attr.label(
                default = Label("@bazel_cc_meta//cc_meta:check_direct_deps_exports"),
                executable = True,
                cfg = "exec",
                doc = "Tool for checking target imports against deps exports.",
            ),
            "_combine_direct_imports": attr.label(
                default = Label("@bazel_cc_meta//cc_meta:combine_direct_imports"),
                executable = True,
                cfg = "exec",
                doc = "Tool for combining classified direct imports.",
            ),
            "_combine_includes_lists": attr.label(
                default = Label("@bazel_cc_meta//cc_meta:combine_includes_lists"),
                executable = True,
                cfg = "exec",
                doc = "Tool for combining includes dumps.",
            ),
            "_identify_direct_includes": attr.label(
                default = Label("@bazel_cc_meta//cc_meta:identify_direct_includes"),
                executable = True,
                cfg = "exec",
                doc = "Tool for classifying imports in includes dumps.",
            ),
            "_run_suppress_stdout": attr.label(
                default = Label("@bazel_cc_meta//cc_meta:run_suppress_stdout"),
                executable = True,
                cfg = "exec",
                doc = "Run a command with stdout to /dev/null.",
            ),
            "_scan_cpp_modules": attr.label(
                default = Label("@bazel_cc_meta//cc_meta:scan_cpp_modules"),
                executable = True,
                cfg = "exec",
                doc = "Tool for scanning C++20 module exports and imports.",
            ),
            "_skipped_tags": attr.string_list(
                default = skipped_tags + _CC_META_DEFAULT_SKIPPED_TAGS,
                doc = "Tags to identify targets to be skipped.",
            ),
            "_target_deviations": attr.label_list(
                default = deviations,
                providers = [CcMetaDeviationsInfo],
            ),
        },
    )

def _expand_template_impl(ctx):
    script = ctx.actions.declare_file(ctx.attr.name)
    ctx.actions.expand_template(
        output = script,
        is_executable = True,
        template = ctx.file._script_template,
        substitutions = {
            "        {target_patterns}": "\n".join(
                ["        {},".format(repr(t)) for t in ctx.attr.targets],
            ),
            "{cc_meta_aspect}": '"--aspects={}"'.format(ctx.attr.cc_meta_aspect),
        },
    )
    return DefaultInfo(files = depset([script]))

_expand_template = rule(
    attrs = {
        "cc_meta_aspect": attr.string(mandatory = True),
        "targets": attr.string_list(mandatory = True),
        "_script_template": attr.label(allow_single_file = True, default = "refresh.py"),
    },
    implementation = _expand_template_impl,
)

def refresh_cc_meta(
        name,
        cc_meta_aspect = "@bazel_cc_meta//:defs.bzl%default_cc_meta_aspect",
        targets = ["@//..."],
        **kwargs):
    """Create a C++ metadata refresh rule.

    Args:
        name: name of rule
        cc_meta_aspect: cc_meta aspect to run on targets
        targets: list of target build patterns
        **kwargs: remaining arguments for generated py_binary rule
    """

    # Generate the core, runnable python script from refresh.py
    script_name = name + ".py"
    _expand_template(name = script_name, targets = targets, cc_meta_aspect = cc_meta_aspect)

    # Combine them so the wrapper calls the main script
    py_binary(name = name, srcs = [script_name], **kwargs)
