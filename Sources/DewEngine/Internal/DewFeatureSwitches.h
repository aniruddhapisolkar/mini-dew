// Chromium's feature-list switches (--disable-features, --enable-features, --disable-blink-features,
// --enable-blink-features) as Dew adds to them in OnBeforeCommandLineProcessing (DewEngineCore.mm). Header-only so the
// engine's unit tests run it without the framework.
#pragma once

#include <algorithm>
#include <array>
#include <cerrno>
#include <cstdint>
#include <cstdlib>
#include <map>
#include <optional>
#include <set>
#include <string>
#include <string_view>
#include <tuple>
#include <utility>
#include <vector>

namespace dew {

inline bool IsFeatureListSpace(char c) { return c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\f' || c == '\v'; }

inline std::string_view TrimFeatureListEntry(std::string_view s) {
  while (!s.empty() && IsFeatureListSpace(s.front())) {
    s.remove_prefix(1);
  }
  while (!s.empty() && IsFeatureListSpace(s.back())) {
    s.remove_suffix(1);
  }
  return s;
}

// The feature one entry of an enabled-features list names (matching Chromium's ParseEnableFeatures -> SplitIntoTwo,
// which trims whitespace around `:`, `.`, and `<` components).
inline std::string FeatureListEntryName(std::string_view entry) {
  entry = TrimFeatureListEntry(entry);
  entry = TrimFeatureListEntry(entry.substr(0, entry.find_first_of(":<.")));
  if (!entry.empty() && entry.front() == '*') {
    entry.remove_prefix(1);
  }
  return std::string(entry);
}

// The feature one entry of a disabled-features list names (matching Chromium's RegisterOverridesFromCommandLine, which
// trims only the comma-delimited entry, strips leading `*`, and splits only at `<`, keeping `.`, `:`, and internal
// spaces literal).
inline std::string DisabledFeatureListEntryName(std::string_view entry) {
  entry = TrimFeatureListEntry(entry);
  if (!entry.empty() && entry.front() == '*') {
    entry.remove_prefix(1);
  }
  return std::string(entry.substr(0, entry.find('<')));
}

// CEF writes its own --disable-features before it calls the app's OnBeforeCommandLineProcessing, and
// base::CommandLine keeps only the last value of a repeated switch, so Dew's list must go after CEF's, never in its
// place. The result: `base` (the value already on the command line), then each entry of `added` naming a feature
// neither has named yet, in order. A feature named in both keeps `base`'s entry. Empty entries are dropped; an entry of
// `base` naming a feature in `dropFromBase` is left out (Dew keeps that feature as it was before CEF's list was kept).
inline std::string MergeFeatureList(std::string_view base, std::string_view added,
                                    const std::vector<std::string>& dropFromBase = {}, bool isDisableList = false) {
  std::string out;
  std::vector<std::string> names;
  const auto has = [](const std::vector<std::string>& list, const std::string& name) {
    return std::find(list.begin(), list.end(), name) != list.end();
  };
  const auto take = [&](std::string_view list, bool fromBase) {
    size_t start = 0;
    while (true) {
      const size_t comma = list.find(',', start);
      const size_t end = comma == std::string_view::npos ? list.size() : comma;
      const std::string_view entry = TrimFeatureListEntry(list.substr(start, end - start));
      const std::string name = isDisableList ? DisabledFeatureListEntryName(entry) : FeatureListEntryName(entry);
      if (!name.empty() && !has(names, name) && !(fromBase && has(dropFromBase, name))) {
        names.push_back(name);
        if (!out.empty()) {
          out += ',';
        }
        out.append(entry);
      }
      if (comma == std::string_view::npos) {
        break;
      }
      start = comma + 1;
    }
  };
  take(base, true);
  take(added, false);
  return out;
}

// Blink runtime feature lists (--enable-blink-features / --disable-blink-features) match exact trimmed tokens without
// base::FeatureList's `:`, `.`, `<`, or `*` syntax.
inline std::string MergeBlinkFeatureList(std::string_view base, std::string_view added) {
  std::string out;
  std::vector<std::string> names;
  const auto has = [](const std::vector<std::string>& list, const std::string& name) {
    return std::find(list.begin(), list.end(), name) != list.end();
  };
  const auto take = [&](std::string_view list) {
    size_t start = 0;
    while (true) {
      const size_t comma = list.find(',', start);
      const size_t end = comma == std::string_view::npos ? list.size() : comma;
      const std::string name(TrimFeatureListEntry(list.substr(start, end - start)));
      if (!name.empty() && !has(names, name)) {
        names.push_back(name);
        if (!out.empty()) {
          out += ',';
        }
        out.append(name);
      }
      if (comma == std::string_view::npos) {
        break;
      }
      start = comma + 1;
    }
  };
  take(base);
  take(added);
  return out;
}

// FedCM (an exception to showing no Chromium UI): on only with Chromium patch 0055 (`dew_fedcm_in_embedder_v1`), whose
// dialogs fall back to Chromium's bubble in Dew's windows (the modal one dereferenced a missing views widget and
// crashed the browser) and whose IdP pop-up Dew can tell apart. Then only the core prompts are on (the account
// chooser in both modes, navigator.login, IdentityProvider.close, disconnect, errors; auto re-authentication never
// happens in Dew, as it also needs the password manager's auto sign-in, which Dew turns off); each
// FedCM feature beyond them is named off, so a later Chromium default can't bring its UI in: the omnibox chip
// (FedCmAmbientUI) and ambient bubble, IdP registration, delegation, FedCM accounts in Chrome's autofill, lightweight
// mode, navigation interception, the identity handler, native IdPs, the IdP metrics endpoint, several IdPs in a button
// request, FedCmEmbedderInitiatedLogin (on by default in 158; Chrome's actor tasks, which Dew doesn't host), and
// SegmentationPlatformFedCmUser (on by default on desktop in 158): its model can set the passive prompt's volume to
// "ambient", the other way into the omnibox chip (FedCmAccountSelectionView::IsAmbientEnabled). Off today only because
// Dew turns the whole segmentation platform off; named here so FedCM doesn't depend on that.
// Without the patch FedCm itself is off, the browser side and the page API.
inline std::string FedCmDisabledFeatures(bool fedcmInEmbedder) {
  return fedcmInEmbedder
             ? "FedCmAmbientUI,FedCmAmbientBubble,FedCmIdPRegistration,FedCmDelegation,FedCmAutofill,"
               "FedCmLightweightMode,FedCmNavigationInterception,FedCmIdentityHandler,FedCmNativeIdPs,"
               "FedCmMetricsEndpoint,FedCmActiveModeMultipleIdentityProviders,FedCmEmbedderInitiatedLogin,"
               "SegmentationPlatformFedCmUser"
             : "FedCm";
}

// The page-side (Blink) twins of the above.
inline std::string FedCmDisabledBlinkFeatures(bool fedcmInEmbedder) {
  return fedcmInEmbedder ? "FedCmIdPRegistration,FedCmDelegation,FedCmAutofill,FedCmLightweightMode,"
                           "FedCmNavigationInterception,FedCmIdentityHandler,FedCmActiveModeMultipleIdentityProviders"
                         : "FedCm";
}

struct V8JsFlagAnalysis {
  bool explicitHeapPercent = false;
  std::optional<bool> predictableOverride;
  bool hasSqrtOverride = false;
};

struct V8HeapFlagAnalysis {
  bool hasHeapGrowingPercent = false;
  bool hasSqrtOverride = false;
  std::set<std::string> explicitSqrtFactors;
};

namespace detail {

// Sorted V8 flag tables extracted from pinned Chromium 158's preprocessed v8/src/flags/flags.cc for shipped
// macOS arm64 (Official_GN_arm64), including aliases and compile-time feature flags.

inline constexpr std::array<std::string_view, 44> kV8StringFlags = {
    "arm_arch", "builtins_effects_src", "csa_trap_on_node", "dump_builtins_hashes_to_file", "dump_wasm_module_path",
    "embedded_src", "embedded_variant", "expose_cputracemark_as", "expose_gc_as", "flag_processing_mode",
    "gc_fake_mmap", "gdbjit_dump_filter", "heap_snapshot_path", "icu_datetime_compat_lang", "logfile",
    "maglev_filter", "maglev_print_filter", "map_counters", "mcpu", "perf_basic_prof_path", "perf_prof_path",
    "print_builtin_code_filter", "print_bytecode_filter", "print_opt_code_filter", "redirect_code_traces_to",
    "sim_arm64_optional_features", "sparkplug_filter", "startup_blob", "startup_src", "target_arch", "target_os",
    "testing_string_flag", "trace_maglev_file_prefix", "trace_turbo_cfg_file", "trace_turbo_file_prefix",
    "trace_turbo_filter", "trace_turbo_path", "turbo_filter", "turbo_log_builtins_count_input",
    "turbo_profiling_input", "turbo_profiling_output", "turbo_verify_machine_graph", "turbolev_phase_filter",
    "wasm_trace_native",
};

inline constexpr std::array<std::string_view, 12> kV8FloatFlags = {
    "external_memory_max_growing_factor", "ineffective_gc_mutator_utilization_threshold",
    "ineffective_gc_size_threshold", "invocation_count_for_osr_factor_while_tiering_in_progress",
    "memory_balancer_c_value", "min_inlining_frequency", "min_maglev_inlining_frequency",
    "osr_from_maglev_interrupt_scale_factor", "reserve_inline_budget_scale_factor",
    "sqrt_allocation_limits_max_growing_factor", "sqrt_allocation_limits_min_growing_factor", "testing_float_flag",
};

inline constexpr std::array<std::string_view, 101> kV8IntFlags = {
    "baseline_batch_compilation_threshold", "bytecode_old_time", "compaction_max_evacuated_bytes_mb",
    "compaction_max_evacuated_bytes_mb_for_optimize_memory", "compaction_max_evacuated_bytes_mb_for_reduce_memory",
    "compaction_target_fragmentation_percent_for_optimize_memory",
    "compaction_target_fragmentation_percent_for_reduce_memory", "concurrent_recompilation_delay",
    "concurrent_recompilation_queue_length", "cppgc_random_gc_interval", "deopt_every_n_times",
    "dump_allocations_digest_at_alloc", "efficiency_mode_delay_turbofan_multiply", "ephemeron_fixpoint_iterations",
    "external_memory_max_reasonable_size", "fast_properties_soft_limit", "fixed_margin_for_input_handling",
    "function_context_cells_max_size", "fuzzer_random_seed", "gc_interval", "gc_stats", "heap_growing_percent",
    "heap_snapshot_on_gc", "histogram_interval", "incremental_marking_hard_trigger",
    "incremental_marking_soft_trigger", "invocation_count_for_early_optimization",
    "invocation_count_for_feedback_allocation", "invocation_count_for_maglev", "invocation_count_for_maglev_osr",
    "invocation_count_for_maglev_with_delay", "invocation_count_for_osr", "invocation_count_for_turbofan",
    "maglev_allocation_folding", "maglev_loop_peeling_max_size", "maglev_loop_peeling_max_size_cumulative",
    "maglev_max_small_graph_size", "maglev_untagged_phis_bisect_limit", "max_inlined_bytecode_size",
    "max_inlined_bytecode_size_absolute", "max_inlined_bytecode_size_cumulative", "max_inlined_bytecode_size_small",
    "max_inlined_bytecode_size_small_total", "max_inlined_bytecode_size_small_with_heapnum_in_out",
    "max_maglev_eager_inlined_bytecode_size", "max_maglev_hard_inline_depth", "max_maglev_inline_depth",
    "max_maglev_inlined_bytecode_size", "max_maglev_inlined_bytecode_size_cumulative",
    "max_maglev_inlined_bytecode_size_small", "max_maglev_inlined_bytecode_size_small_total",
    "max_maglev_inlined_bytecode_size_small_with_heapnum_in_out", "max_maglev_optimized_bytecode_size",
    "max_optimized_bytecode_size", "max_serializer_nesting", "max_stack_trace_source_length",
    "max_turbolev_eager_inlined_bytecode_size", "max_turbolev_inline_depth", "max_valid_polymorphic_map_count",
    "max_wasm_functions", "maximum_global_heap_limit_factor", "minimum_invocations_after_ic_update",
    "minimum_invocations_before_optimization", "minor_ms_page_promotion_max_lab_threshold",
    "minor_ms_page_promotion_threshold", "osr_from_maglev", "page_promotion_threshold",
    "print_wasm_code_function_index", "prof_sampling_interval", "random_gc_interval", "random_seed",
    "regexp_tier_up_ticks", "retain_maps_for_n_gc", "semi_space_growth_factor", "sqrt_allocation_limits_factor",
    "sqrt_allocation_limits_minimal_factor", "sqrt_allocation_limits_slow_factor", "stack_size", "stack_trace_limit",
    "stress_runs", "stress_sampling_allocation_profiler", "switch_table_spread_threshold", "testing_int_flag",
    "testing_prng_seed", "trace_allocation_stack_interval", "trace_duplicate_threshold_kb", "v8_os_page_size",
    "wasm_caching_hard_threshold", "wasm_caching_threshold", "wasm_caching_timeout_ms", "wasm_capi_thread_pool_size",
    "wasm_debug_mask_for_testing", "wasm_eager_tier_up_function", "wasm_max_initial_code_space_reservation",
    "wasm_num_compilation_tasks", "wasm_stack_pool_capacity_mb", "wasm_stack_switching_stack_size",
    "wasm_tier_mask_for_testing", "wasm_tier_up_filter", "wasm_tiering_budget", "wasm_wrapper_tiering_budget",
};

inline constexpr std::array<std::string_view, 32> kV8Uint32Flags = {
    "concurrent_maglev_max_threads", "concurrent_marking_max_worker_num", "concurrent_sparkplug_max_threads",
    "concurrent_turbofan_max_threads", "cpu_profiler_sampling_interval", "double_string_cache_size",
    "gc_memory_reducer_start_delay_ms", "heap_snapshot_string_limit", "high_end_android_physical_memory_threshold",
    "homomorphic_ic_count", "json_parse_max_heuristically_internalized_strings",
    "lazy_compile_dispatcher_max_threads", "max_opt", "memory_reducer_delay_ms", "memory_reducer_gc_count",
    "minor_gc_task_trigger", "minor_ms_concurrent_marking_trigger", "minor_ms_max_page_age",
    "minor_ms_min_new_space_capacity_for_concurrent_marking_mb", "osr_to_tierup", "proto_assign_seq_opt_count",
    "regexp_backtracks_before_fallback", "scavenger_chaos_mode_threshold", "smi_string_cache_size",
    "stress_lazy_compilation", "stress_marking", "stress_scavenge", "switch_table_min_cases",
    "wasm_max_code_space_size_mb", "wasm_max_committed_code_mb", "wasm_max_mem_pages", "wasm_max_table_size",
};

inline constexpr std::array<std::string_view, 24> kV8Uint64Flags = {
    "experimental_regexp_engine_capture_group_opt_max_memory_usage", "hash_seed", "initial_heap_size",
    "initial_old_space_size", "initial_shared_heap_size", "max_heap_size", "max_large_page_pool_size",
    "max_old_space_size", "max_semi_space_size", "max_shared_heap_size", "memory_pool_timeout",
    "min_semi_space_size", "minor_ms_min_lab_size_kb", "mock_arraybuffer_allocator_limit",
    "preconfigured_old_space_size", "wasm_deopts_per_function_limit", "wasm_disassembly_max_mb",
    "wasm_inlining_budget", "wasm_inlining_factor", "wasm_inlining_max_size", "wasm_inlining_min_budget",
    "wasm_loop_peeling_max_size", "wasm_max_module_size", "zone_stats_tolerance",
};

inline constexpr std::array<std::string_view, 789> kV8BoolFlags = {
    "abort_on_bad_builtin_profile_data", "abort_on_far_code_range", "abort_on_uncaught_exception",
    "additive_safe_int_feedback", "adjust_os_scheduling_parameters", "allocation_buffer_parking",
    "allocation_site_pretenuring", "allocation_site_tracking", "allow_natives_for_differential_fuzzing",
    "allow_natives_syntax", "allow_unsafe_function_constructor", "always_osr", "always_osr_from_maglev",
    "always_sparkplug", "always_specialize_for_script_context", "always_use_string_forwarding_table",
    "analyze_environment_liveness", "array_destructure_bytecode", "assert_types", "async_stack_traces",
    "baseline_batch_compilation", "battery_saver_mode", "better_code_range_allocation", "black_allocated_pages",
    "builtin_subclassing", "builtins_in_stack_traces", "cache_property_key_string_adds",
    "cache_prototype_transitions", "cet_compatible", "check_handle_count", "clear_exceptions_on_js_entry",
    "clear_free_memory", "clone_object_sidestep_transitions", "code_cache_source_hash_sha256", "code_comments",
    "code_stats", "compact", "compact_code_space", "compact_on_every_full_gc", "compact_with_stack",
    "compaction_on_regular_gcs", "compilation_cache", "compile_hints_magic", "concurrent_array_buffer_sweeping",
    "concurrent_builtin_generation", "concurrent_cache_deserialization", "concurrent_maglev_high_priority_threads",
    "concurrent_marking", "concurrent_marking_high_priority_threads", "concurrent_minor_ms_marking",
    "concurrent_osr", "concurrent_recompilation", "concurrent_recompilation_front_running", "concurrent_sparkplug",
    "concurrent_sparkplug_high_priority_threads", "concurrent_sweeping", "concurrent_turbo_tracing",
    "conservative_stack_scanning", "correctness_fuzzer_cross_arch_suppressions", "correctness_fuzzer_suppressions",
    "cppgc_young_generation", "cppheap_concurrent_marking", "cppheap_incremental_marking", "debug_code",
    "deduplicate_heap_number_requests", "default_to_experimental_regexp_engine", "detailed_line_info",
    "detect_ineffective_gcs_near_heap_limit", "developer_only_features", "dict_property_const_tracking",
    "direct_handle", "disable_abortjs", "disable_loop_stack_checks", "disable_optimizing_compilers",
    "disable_write_barriers", "disallow_code_generation_from_strings", "disallow_developer_only_features",
    "disallow_unsafe_flags", "drumbrake_exnref", "dump_wasm_module", "ecma402_icu4x_plural_rules", "efficiency_mode",
    "efficiency_mode_disable_turbofan", "empty_context_extension_dep", "empty_shared_heap", "enable_32dregs",
    "enable_allocation_folding", "enable_armv7", "enable_armv8", "enable_avx", "enable_avx2", "enable_avx_vnni",
    "enable_avx_vnni_int8", "enable_bmi1", "enable_bmi2", "enable_enumerated_keyed_access_bytecode",
    "enable_etw_by_custom_filter_only", "enable_etw_stack_walking", "enable_experimental_regexp_engine",
    "enable_experimental_regexp_engine_on_excessive_backtracks", "enable_f16c", "enable_fma3",
    "enable_lazy_source_positions", "enable_lzcnt", "enable_neon", "enable_popcnt", "enable_queue_microtask",
    "enable_regexp_unaligned_accesses", "enable_sahf", "enable_sharedarraybuffer_per_context", "enable_slow_asserts",
    "enable_source_at_csa_bind", "enable_sse3", "enable_sse4_1", "enable_sse4_2", "enable_ssse3", "enable_sudiv",
    "enable_testing_opcode_in_wasm", "enable_unconditional_write_barriers", "enable_vfp3",
    "enforce_global_heap_limit", "etw_trace_debug", "experimental", "experimental_flush_embedded_blob_icache",
    "experimental_fuzzing", "experimental_regexp_engine_capture_group_opt",
    "experimental_report_exceptions_from_callbacks", "experimental_stack_trace_frames",
    "experimental_turbo_instruction_scheduling", "expose_async_hooks", "expose_externalize_string", "expose_gc",
    "expose_inspector_scripts", "expose_memory_corruption_api", "expose_statistics", "expose_trigger_failure",
    "extensible_ro_snapshot", "fast_api_allow_float_in_sim", "fast_api_indexof", "fast_api_iterable_to_list",
    "fast_map_update", "fast_proxy_ic", "feedback_normalization", "fixed_array_bounds_checks", "flush_baseline_code",
    "flush_bytecode", "flush_liftoff_code", "for_of_optimization", "force_emit_interrupt_budget_checks",
    "force_long_branches", "force_memory_protection_keys", "force_slow_path", "forin_enumerator_holder",
    "freeze_flags_after_init", "freeze_forces_marking_finalization", "function_context_cells", "future",
    "future_wasm_simd_opt", "fuzzer_gc_analysis", "fuzzilli_enable_optimized_code_coverage", "fuzzing",
    "fuzzing_and_concurrent_recompilation", "gc_global", "gc_speed_uses_counters", "gdbjit", "gdbjit_dump",
    "gdbjit_full", "handle_weak_ref_weakly_in_minor_gc", "hard_abort", "harmony", "harmony_import_attributes",
    "harmony_intl_best_fit_matcher", "harmony_shadow_realm", "harmony_shipping", "harmony_struct",
    "harmony_temporal", "heap_profiler_trace_objects", "heap_profiler_use_embedder_graph", "heap_snapshot_on_oom",
    "help", "high_end_android", "hole_fuzzing", "homomorphic_ic", "icu_timezone_data", "idle_gc_on_context_disposal",
    "ignition_elide_noneffectful_bytecodes", "ignition_elide_redundant_tdz_checks",
    "ignition_filter_expression_positions", "ignition_reo", "ignition_share_named_property_feedback",
    "incremental_marking", "incremental_marking_for_gc_in_background", "incremental_marking_task",
    "incremental_marking_unified_schedule", "inline_date_accessors", "inline_new", "intel_jcc_erratum_mitigation",
    "internalize_on_the_fly", "interpreted_frames_native_stack", "intl_date_time_pattern_generator_cache_eviction",
    "is_standalone_d8_shell", "jit_fuzzing", "jitless", "js_decorators", "js_defer_import_eval",
    "js_esm_ns_reexport", "js_immutable_arraybuffer", "js_import_bytes", "js_import_text", "js_iterator_includes",
    "js_iterator_join", "js_iterator_sequencing", "js_joint_iteration", "js_nonextensible_applies_to_private",
    "js_postmessage_share_immutable_arraybuffer", "js_pr_3883", "js_regexp_buffer_boundaries", "js_shipping",
    "js_source_phase_imports", "js_staging", "json_stringify_fast_path", "large_page_pool", "late_heap_limit_check",
    "lazy", "lazy_compile_dispatcher", "lazy_eval", "lazy_feedback_allocation", "lazy_new_space_shrinking",
    "lazy_streaming", "liftoff", "liftoff_only", "lite_mode", "ll_prof", "local_off_stack_check", "log", "log_all",
    "log_code", "log_code_disassemble", "log_colour", "log_deopt", "log_feedback_vector", "log_function_events",
    "log_ic", "log_internal_timer_events", "log_maps", "log_maps_details", "log_or_trace_osr", "log_source_code",
    "log_source_position", "log_timer_events", "logfile_per_isolate", "maglev", "maglev_as_top_tier",
    "maglev_assert", "maglev_assert_stack_size", "maglev_assert_types", "maglev_break_on_entry",
    "maglev_build_code_on_background", "maglev_cons_string_elision", "maglev_cse", "maglev_deopt_data_on_background",
    "maglev_destroy_on_background", "maglev_disable_builtin_reducers", "maglev_escape_analysis",
    "maglev_function_context_specialization", "maglev_future", "maglev_hoist_osr_value_phi_untagging",
    "maglev_inline_api_calls", "maglev_inline_date_accessors", "maglev_inlining", "maglev_licm",
    "maglev_loop_peeling", "maglev_non_eager_inlining", "maglev_object_tracking", "maglev_optimistic_peeled_loops",
    "maglev_osr", "maglev_overwrite_budget", "maglev_overwrite_osr_budget", "maglev_poly_calls",
    "maglev_pretenure_store_values", "maglev_print_bytecode", "maglev_print_feedback", "maglev_print_inlined",
    "maglev_print_provenance", "maglev_range_analysis", "maglev_range_verification", "maglev_reuse_stack_slots",
    "maglev_speculative_hoist_phi_untagging", "maglev_stats", "maglev_stats_nvp", "maglev_truncation",
    "maglev_untagged_phis", "maglev_use_unreliable_maps", "maglev_verify_dominance", "managed_zone_memory",
    "managed_zone_memory_for_isolate_independent_memory", "manual_evacuation_candidates_selection", "max_lazy",
    "mega_dom_ic", "memory_balancer", "memory_pool", "memory_pool_release_on_malloc_failures",
    "memory_pool_share_memory_on_teardown", "memory_protection_keys", "memory_reducer",
    "memory_reducer_for_small_heaps", "memory_reducer_limit_based", "memory_saver_mode",
    "merge_background_deserialized_script_with_compilation_cache", "minor_gc_task",
    "minor_gc_task_with_lower_priority", "minor_ms", "minor_ms_shortcut_strings", "minor_ms_trace_fragmentation",
    "mock_arraybuffer_allocator", "move_object_start", "native_code_counters", "omit_default_ctors", "opt",
    "optimize_for_input_handling", "optimize_for_size", "optimize_gc_for_battery",
    "optimize_maglev_optimizes_to_turbofan", "optimize_on_next_call_optimizes_to_maglev", "page_promotion",
    "parallel_compaction", "parallel_compile_tasks_for_eager_toplevel", "parallel_compile_tasks_for_lazy",
    "parallel_gc_clearing", "parallel_marking", "parallel_pause_for_gc_in_background", "parallel_pointer_update",
    "parallel_reclaim_unmodified_wrappers", "parallel_scavenge", "parse_only", "partial_constant_pool",
    "perf_basic_prof", "perf_basic_prof_only_functions", "perf_prof", "perf_prof_annotate_wasm",
    "perf_prof_delete_file", "perf_prof_unwinding_info", "perfetto_code_logger", "precise_object_pinning",
    "predictable", "predictable_gc_schedule", "print_all_exceptions", "print_ast", "print_break_location",
    "print_builtin_code", "print_builtin_size", "print_bytecode", "print_code", "print_code_verbose",
    "print_deopt_stress", "print_feature_flags_json", "print_flag_values", "print_gc_clearing_dependency_graph",
    "print_global_handles", "print_handles", "print_maglev_code", "print_maglev_deopt_verbose", "print_maglev_graph",
    "print_maglev_graphs", "print_opt_code", "print_opt_source", "print_regexp_bytecode", "print_regexp_code",
    "print_regexp_graph", "print_scopes", "print_turbolev_frontend", "print_turbolev_inline_functions",
    "print_wasm_code", "print_wasm_offheap_memory_size", "print_wasm_stub_code", "private_field_bytecodes", "prof",
    "prof_browser_mode", "prof_cpp", "prof_include_idle", "profile_deserialization", "profile_guided_optimization",
    "profile_guided_optimization_for_empty_feedback_vector", "profile_heap_snapshot",
    "proto_assign_seq_lazy_func_opt", "proto_assign_seq_opt", "randomize_all_allocations", "rcs", "rcs_cpu_time",
    "reclaim_unmodified_wrappers", "redirect_code_traces", "regexp_assemble_from_bytecode", "regexp_atomic_loop",
    "regexp_interpret_all", "regexp_jit_all", "regexp_masked_dispatch", "regexp_optimization",
    "regexp_peephole_optimization", "regexp_possessive_quantifier", "regexp_quick_check", "regexp_results_cache",
    "regexp_simd", "regexp_simd_in_rc", "regexp_tier_up", "regexp_unroll", "rehash_snapshot",
    "reopt_after_lazy_deopts", "reorder_builtins", "resize_large_object", "run_as_sandbox_security_poc",
    "run_as_security_poc", "runtime_call_stats", "safepoint_bump_qos_class",
    "sampling_heap_profiler_suppress_randomness", "sandbox_fuzzing", "sandbox_prohibit_insecure_mode",
    "sandbox_testing", "sandbox_trap_fuzzing", "scavenger_chaos_mode", "scavenger_conservative_object_pinning",
    "scavenger_precise_object_pinning", "scavenger_promote_quarantined_pages", "scavenger_updates_allocation_limit",
    "script_context_cells", "script_streaming", "serialization_statistics", "shared_heap", "shared_string_table",
    "shared_strings", "short_builtin_calls", "shortcut_strings_with_stack", "sim_abort_on_bad_auth", "sim_arm64_tbi",
    "simulator_debugger", "single_generation", "single_threaded", "single_threaded_gc",
    "single_threaded_gc_in_background", "slow_debug_code", "slow_histograms", "sparkplug", "sparkplug_inline_smi",
    "sparkplug_needs_short_builtins", "sparkplug_plus", "sqrt_allocation_limits", "stack_trace_on_illegal",
    "sticky_mark_bits", "stress_background_compile", "stress_branch_hinting", "stress_compaction",
    "stress_compaction_random", "stress_concurrent_allocation", "stress_concurrent_inlining",
    "stress_concurrent_inlining_attach_code", "stress_descriptor_array_trimming", "stress_flush_code",
    "stress_gc_during_compilation", "stress_ic", "stress_incremental_marking", "stress_inline", "stress_lazy",
    "stress_lazy_source_positions", "stress_maglev", "stress_per_context_marking_worklist",
    "stress_scavenger_conservative_object_pinning", "stress_scavenger_conservative_object_pinning_random",
    "stress_snapshot", "stress_wasm_code_gc", "stress_wasm_memory_moving", "stress_wasm_stack_switching",
    "strict_termination_checks", "string_slices", "super_ic", "superspreading", "target_is_simulator",
    "test_only_unsafe", "test_small_max_function_context_stub_size", "testing_bool_flag", "testing_bool_flag_A",
    "testing_bool_flag_B", "testing_bool_flag_C", "testing_maybe_bool_flag", "text_is_readable", "torque_dwarf",
    "trace", "trace_all_uses", "trace_backing_store", "trace_baseline", "trace_baseline_batch_compilation",
    "trace_block_coverage", "trace_code_range_allocation", "trace_compilation_dependencies",
    "trace_compiler_dispatcher", "trace_concurrent_marking", "trace_concurrent_recompilation",
    "trace_context_disposal", "trace_contexts", "trace_creation_allocation_sites", "trace_deopt",
    "trace_deopt_verbose", "trace_deserialization", "trace_detached_contexts", "trace_elements_transitions",
    "trace_environment_liveness", "trace_evacuation", "trace_evacuation_candidates",
    "trace_experimental_regexp_engine", "trace_file_names", "trace_flush_code", "trace_for_in_enumerate",
    "trace_fragmentation", "trace_fragmentation_verbose", "trace_gc", "trace_gc_freelists",
    "trace_gc_freelists_verbose", "trace_gc_heap_layout", "trace_gc_heap_layout_ignore_minor_gc",
    "trace_gc_ignore_scavenger", "trace_gc_nvp", "trace_gc_object_stats", "trace_gc_object_stats_all_objects",
    "trace_gc_verbose", "trace_generalization", "trace_heap_broker", "trace_heap_broker_verbose",
    "trace_ignition_codegen", "trace_incremental_marking", "trace_isolates", "trace_json_parse_internalization",
    "trace_lazy", "trace_liftoff", "trace_maglev", "trace_maglev_escape_analysis", "trace_maglev_graph_building",
    "trace_maglev_graph_optimizer", "trace_maglev_inlining", "trace_maglev_kna", "trace_maglev_kna_processor",
    "trace_maglev_loop_speeling", "trace_maglev_object_tracking", "trace_maglev_phi_untagging",
    "trace_maglev_range_analysis", "trace_maglev_regalloc", "trace_maglev_scope_info", "trace_maglev_truncation",
    "trace_memory_balancer", "trace_memory_reducer", "trace_migration", "trace_minor_ms_parallel_marking",
    "trace_module_status", "trace_mutator_utilization", "trace_normalization", "trace_number_string_cache",
    "trace_opt", "trace_opt_stats", "trace_opt_status", "trace_opt_verbose", "trace_osr", "trace_page_promotions",
    "trace_parallel_scavenge", "trace_pending_allocations", "trace_pretenuring", "trace_pretenuring_statistics",
    "trace_protector_invalidation", "trace_prototype_users", "trace_rail", "trace_read_only_promotion",
    "trace_read_only_promotion_verbose", "trace_regexp_assembler", "trace_regexp_bytecodes", "trace_regexp_compiler",
    "trace_regexp_exec", "trace_regexp_exec_ool_subjects", "trace_regexp_graph", "trace_regexp_graph_building",
    "trace_regexp_parser", "trace_regexp_peephole_optimization", "trace_regexp_tier_up", "trace_representation",
    "trace_resize_large_object", "trace_serializer", "trace_side_effect_free_debug_evaluate",
    "trace_store_elimination", "trace_stress_marking", "trace_stress_scavenge", "trace_temporal",
    "trace_track_allocation_sites", "trace_turbo", "trace_turbo_alloc", "trace_turbo_bailouts", "trace_turbo_ceq",
    "trace_turbo_escape", "trace_turbo_graph", "trace_turbo_inlining", "trace_turbo_instruction_scheduling",
    "trace_turbo_jt", "trace_turbo_load_elimination", "trace_turbo_loop", "trace_turbo_reduction",
    "trace_turbo_scheduled", "trace_turbo_scheduler", "trace_turbo_stack_accesses", "trace_turbo_trimming",
    "trace_turbo_types", "trace_turbolev_escape_analysis", "trace_unmapper", "trace_verify_csa", "trace_wasm",
    "trace_wasm_code_gc", "trace_wasm_compilation_hints", "trace_wasm_compilation_times", "trace_wasm_compiler",
    "trace_wasm_decoder", "trace_wasm_generate_compilation_hints", "trace_wasm_globals", "trace_wasm_inlining",
    "trace_wasm_instances", "trace_wasm_lazy_compilation", "trace_wasm_loop_peeling", "trace_wasm_memory",
    "trace_wasm_native_heap", "trace_wasm_offheap_memory", "trace_wasm_serialization", "trace_wasm_simd_shuffle",
    "trace_wasm_stack_switching", "trace_wasm_streaming", "trace_wasm_typer", "trace_with_compilation_id",
    "trace_zone_stats", "trace_zone_type_stats", "track_array_buffer_views", "track_detached_contexts",
    "track_field_types", "track_gc_object_stats", "transition_strings_during_gc_with_stack", "trap_on_abort",
    "turbo_allocation_folding", "turbo_always_optimize_spills", "turbo_cf_optimization", "turbo_elide_frames",
    "turbo_escape", "turbo_fast_api_calls", "turbo_inline_array_builtins", "turbo_inline_js_wasm_calls",
    "turbo_inlining", "turbo_instruction_scheduling", "turbo_jt", "turbo_load_elimination", "turbo_loop_peeling",
    "turbo_loop_rotation", "turbo_loop_variable", "turbo_move_optimization", "turbo_optimize_apply",
    "turbo_optimize_inlined_js_wasm_wrappers", "turbo_optimize_math_minmax", "turbo_profiling",
    "turbo_profiling_verbose", "turbo_rewrite_far_jumps", "turbo_splitting", "turbo_stats", "turbo_stats_nvp",
    "turbo_stats_wasm", "turbo_store_elimination", "turbo_stress_instruction_scheduling", "turbo_string_builder",
    "turbo_typer_hardening", "turbo_verify", "turbo_verify_allocation", "turbo_wasm_address_reassociation",
    "turbofan", "turbofan_additive_safe_int_feedback", "turbofan_inline_date_accessors", "turbolev",
    "turbolev_additive_safe_int_feedback", "turbolev_eager_loop_peeling_osr", "turbolev_escape_analysis",
    "turbolev_future", "turbolev_non_eager_inlining", "turbolev_non_eager_loop_peeling",
    "turbolev_trace_loop_peeling", "turbolev_truncated_int32_phis", "turbolev_untagged_phis", "turboshaft",
    "turboshaft_assert_types", "turboshaft_enable_debug_features", "turboshaft_load_elimination",
    "turboshaft_loop_optimization", "turboshaft_loop_unrolling", "turboshaft_random_rescheduling",
    "turboshaft_string_concat_escape_analysis", "turboshaft_trace_emitted", "turboshaft_trace_if_else_to_switch",
    "turboshaft_trace_intermediate_reductions", "turboshaft_trace_load_elimination", "turboshaft_trace_reduction",
    "turboshaft_trace_store_store_elimination", "turboshaft_trusted_load_elimination",
    "turboshaft_typed_optimizations", "turboshaft_wasm_load_elimination", "typed_array_length_loading",
    "unbox_double_arrays", "unmap_holes", "use_external_strings", "use_ic", "use_icu4x_normalizer",
    "use_marking_progress_bar", "use_original_message_for_stack_trace", "use_osr", "use_std_math_pow", "use_strict",
    "validate_generated_code", "validate_generated_code_include_code", "validate_generated_code_non_fatal",
    "verify_bytecode_full", "verify_bytecode_light", "verify_code_merge", "verify_csa",
    "verify_get_js_builtin_state", "verify_heap", "verify_predictable", "verify_simplified_lowering",
    "verify_snapshot_checksum", "verify_turboshaft", "verify_write_barriers", "vtune_prof_annotate_wasm",
    "warn_about_builtin_profile_data", "wasm_acquire_release", "wasm_allow_mixed_eh_for_testing",
    "wasm_assert_types", "wasm_assume_ref_cast_succeeds", "wasm_bounds_checks", "wasm_bulkmem_inlining",
    "wasm_code_coverage", "wasm_code_gc", "wasm_compact_imports", "wasm_compilation_hints",
    "wasm_custom_descriptors", "wasm_custom_descriptors_permitted", "wasm_deinterleave_loads", "wasm_deopt",
    "wasm_dynamic_tiering", "wasm_enforce_bounds_checks", "wasm_fast_api", "wasm_fp16", "wasm_fuzzer_gen_test",
    "wasm_generate_compilation_hints", "wasm_generic_wrapper", "wasm_growable_stacks", "wasm_imported_strings_utf8",
    "wasm_in_js_inlining_body", "wasm_in_js_inlining_opt", "wasm_in_js_inlining_wrapper", "wasm_inlining",
    "wasm_inlining_call_indirect", "wasm_inlining_ignore_call_counts", "wasm_instruction_tracing", "wasm_jitless",
    "wasm_jitless_if_available_for_testing", "wasm_js_interop", "wasm_lazy_compilation", "wasm_legacy_eh",
    "wasm_loop_peeling", "wasm_loop_unrolling", "wasm_math_intrinsics", "wasm_memory64_trap_handling",
    "wasm_memory_control", "wasm_merged_descriptors", "wasm_native_module_cache", "wasm_opt",
    "wasm_partial_oob_writes_are_noops", "wasm_pgo_from_file", "wasm_pgo_to_file", "wasm_random_rescheduling",
    "wasm_ref_cast_nop", "wasm_shared", "wasm_simd_opt", "wasm_skip_bounds_checks", "wasm_skip_null_checks",
    "wasm_stack_checks", "wasm_staging", "wasm_stringref", "wasm_sync_tier_up", "wasm_test_streaming",
    "wasm_tier_up", "wasm_unsafe_fast_api_wrapper", "wasm_wasmfx", "wasm_wide_arithmetic", "win64_unwinding_info",
    "zero_unused_memory",
};

inline std::string NormalizeV8FlagName(std::string_view s) {
  std::string out(s);
  std::replace(out.begin(), out.end(), '-', '_');
  return out;
}

inline bool MatchesNormalizedV8Flag(std::string_view normalized, std::string_view canonicalFlagSuffix,
                                    bool matchNegated) {
  if (normalized == canonicalFlagSuffix) {
    return true;
  }
  if (!matchNegated || normalized.rfind("no", 0) != 0) {
    return false;
  }
  std::string_view rest = normalized.substr(2);
  if (!rest.empty() && rest.front() == '_') {
    rest.remove_prefix(1);
  }
  return rest == canonicalFlagSuffix;
}

// Mirrors Chromium's base::UnescapeValue (PATH_SEPARATORS | URL_SPECIAL_CHARS_EXCEPT_PATH_SEPARATORS, without SPACES),
// including Chromium's ShouldUnescapeCodePoint banned Unicode list (%00..%20, %C2%A0 NBSP, BiDi, etc.).
inline std::string UnescapeFieldTrialValue(std::string_view s) {
  auto hexVal = [](char c) -> int {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
  };
  auto decodeByte = [&](size_t idx, unsigned char& outByte) -> bool {
    if (idx + 2 >= s.size() || s[idx] != '%') return false;
    const int hi = hexVal(s[idx + 1]);
    const int lo = hexVal(s[idx + 2]);
    if (hi < 0 || lo < 0) return false;
    outByte = static_cast<unsigned char>((hi << 4) | lo);
    return true;
  };
  auto shouldUnescapeCodePoint = [](uint32_t cp) -> bool {
    if (cp < 0x80) return cp > 0x20;
    return !(
        cp == 0x0085 || cp == 0x00A0 || cp == 0x00AD || cp == 0x034F ||
        (cp >= 0x0600 && cp <= 0x0605) || cp == 0x061C || cp == 0x06DD || cp == 0x070F || cp == 0x08E2 ||
        cp == 0x115F || cp == 0x1160 || cp == 0x1680 || cp == 0x17B4 || cp == 0x17B5 ||
        (cp >= 0x180B && cp <= 0x180E) || (cp >= 0x2000 && cp <= 0x200F) ||
        (cp >= 0x2028 && cp <= 0x202F) || (cp >= 0x205F && cp <= 0x206F) ||
        cp == 0x2800 || cp == 0x3000 || cp == 0x3164 ||
        (cp >= 0xFE00 && cp <= 0xFE0F) || cp == 0xFEFF || cp == 0xFFA0 ||
        (cp >= 0xFFF0 && cp <= 0xFFFB) || cp == 0x110BD || cp == 0x110CD ||
        (cp >= 0x13430 && cp <= 0x13438) || (cp >= 0x1BCA0 && cp <= 0x1BCA3) ||
        (cp >= 0x1D173 && cp <= 0x1D17A) || cp == 0x1F50F || cp == 0x1F510 ||
        cp == 0x1F512 || cp == 0x1F513 || (cp >= 0xE0000 && cp <= 0xE0FFF));
  };
  std::string out;
  out.reserve(s.size());
  for (size_t i = 0; i < s.size();) {
    unsigned char b0 = 0;
    if (!decodeByte(i, b0)) {
      out.push_back(s[i++]);
      continue;
    }
    uint32_t cp = 0;
    size_t seqLen = 0;
    unsigned char bytes[4] = {b0, 0, 0, 0};
    if (b0 < 0x80) {
      cp = b0;
      seqLen = 1;
    } else if ((b0 & 0xE0) == 0xC0 && decodeByte(i + 3, bytes[1]) && (bytes[1] & 0xC0) == 0x80) {
      cp = ((b0 & 0x1Fu) << 6) | (bytes[1] & 0x3Fu);
      if (cp >= 0x80) seqLen = 2;
    } else if ((b0 & 0xF0) == 0xE0 && decodeByte(i + 3, bytes[1]) && (bytes[1] & 0xC0) == 0x80 &&
               decodeByte(i + 6, bytes[2]) && (bytes[2] & 0xC0) == 0x80) {
      cp = ((b0 & 0x0Fu) << 12) | ((bytes[1] & 0x3Fu) << 6) | (bytes[2] & 0x3Fu);
      if (cp >= 0x800 && !(cp >= 0xD800 && cp <= 0xDFFF)) seqLen = 3;
    } else if ((b0 & 0xF8) == 0xF0 && decodeByte(i + 3, bytes[1]) && (bytes[1] & 0xC0) == 0x80 &&
               decodeByte(i + 6, bytes[2]) && (bytes[2] & 0xC0) == 0x80 &&
               decodeByte(i + 9, bytes[3]) && (bytes[3] & 0xC0) == 0x80) {
      cp = ((b0 & 0x07u) << 18) | ((bytes[1] & 0x3Fu) << 12) | ((bytes[2] & 0x3Fu) << 6) | (bytes[3] & 0x3Fu);
      if (cp >= 0x10000 && cp <= 0x10FFFF) seqLen = 4;
    }
    if (seqLen == 0) {
      out.push_back(static_cast<char>(b0));
      i += 3;
    } else if (shouldUnescapeCodePoint(cp)) {
      for (size_t k = 0; k < seqLen; ++k) {
        out.push_back(static_cast<char>(bytes[k]));
      }
      i += seqLen * 3;
    } else {
      out.append(s.substr(i, seqLen * 3));
      i += seqLen * 3;
    }
  }
  return out;
}

// Mirrors FieldTrial::ParseFieldTrialsString + FieldTrialList::CreateTrialsFromFieldTrialStatesInternal: rejects the
// entire string on syntax error, and stops creating remaining trials on the first group conflict for an existing trial.
inline void ApplyFieldTrialsString(std::string_view trialsString, std::map<std::string, std::string>& activeGroups,
                                   std::set<std::string>* activatedTrials = nullptr) {
  struct TrialEntry {
    std::string_view trial;
    std::string_view group;
    bool activated = false;
  };
  std::vector<TrialEntry> parsed;
  size_t nextItem = 0;
  while (nextItem < trialsString.size()) {
    const size_t trialEnd = trialsString.find('/', nextItem);
    if (trialEnd == std::string_view::npos || nextItem == trialEnd) {
      return;
    }
    size_t groupEnd = trialsString.find('/', trialEnd + 1);
    if (groupEnd == std::string_view::npos) {
      groupEnd = trialsString.size();
    }
    if (trialEnd + 1 == groupEnd) {
      return;
    }
    bool activated = false;
    if (trialsString[nextItem] == '*') {
      if (trialEnd - nextItem == 1) {
        return;
      }
      ++nextItem;
      activated = true;
    }
    parsed.push_back(TrialEntry{trialsString.substr(nextItem, trialEnd - nextItem),
                                trialsString.substr(trialEnd + 1, groupEnd - (trialEnd + 1)), activated});
    nextItem = groupEnd + 1;
  }
  for (const TrialEntry& entry : parsed) {
    auto [it, inserted] = activeGroups.emplace(std::string(entry.trial), std::string(entry.group));
    if (!inserted && it->second != entry.group) {
      return;
    }
    if (entry.activated && activatedTrials) {
      activatedTrials->insert(std::string(entry.trial));
    }
  }
}

struct ParsedEnableEntry {
  std::string rawName;
  std::string study;
  std::string group;
  std::string_view params;
  bool valid = false;
};

inline ParsedEnableEntry ParseEnableFeatureEntry(std::string_view entry) {
  ParsedEnableEntry out;
  auto splitTwo = [](std::string_view input, char delim, std::string_view& left, std::string_view& right) {
    const size_t pos = input.find(delim);
    if (pos == std::string_view::npos) {
      left = input;
      right = {};
      return true;
    }
    if (input.find(delim, pos + 1) != std::string_view::npos) {
      return false;
    }
    left = input.substr(0, pos);
    right = input.substr(pos + 1);
    return true;
  };
  std::string_view first;
  std::string_view group;
  std::string_view study;
  if (!splitTwo(entry, ':', first, out.params) || !splitTwo(first, '.', first, group) ||
      !splitTwo(first, '<', first, study)) {
    return out;
  }
  out.rawName = std::string(TrimFeatureListEntry(first));
  out.study = std::string(TrimFeatureListEntry(study));
  out.group = std::string(TrimFeatureListEntry(group));
  out.params = TrimFeatureListEntry(out.params);
  if (!out.params.empty()) {
    if (out.study.empty()) {
      out.study = "Study" + out.rawName;
    }
    if (out.group.empty()) {
      out.group = "Group" + out.rawName;
    }
  }
  out.valid = !out.rawName.empty();
  return out;
}

template <typename MatchFn>
inline bool ParseFieldTrialParamList(std::string_view params, MatchFn&& onParamKey) {
  // Matches Chromium's SplitString("", "/", TRIM_WHITESPACE, SPLIT_WANT_ALL) returning 0 items (even -> valid).
  if (params.empty()) {
    return true;
  }
  size_t p = 0;
  size_t partCount = 0;
  while (p <= params.size()) {
    const size_t slash = params.find('/', p);
    const size_t segEnd = slash == std::string_view::npos ? params.size() : slash;
    const std::string_view seg = TrimFeatureListEntry(params.substr(p, segEnd - p));
    if ((partCount % 2) == 0 && slash != std::string_view::npos) {
      onParamKey(NormalizeV8FlagName(UnescapeFieldTrialValue(seg)));
    }
    ++partCount;
    if (slash == std::string_view::npos) {
      break;
    }
    p = slash + 1;
  }
  return (partCount % 2) == 0;
}

}  // namespace detail

namespace detail {

struct V8FlagReplayState {
  int heapGrowingPercent = 0;
  std::optional<bool> predictableOverride;
  bool hasSqrtOverride = false;
  std::set<std::string> explicitSqrtFactors;
};

// Replays one whitespace-delimited V8 flag string through pinned Chromium 158's
// v8::internal::FlagList::SetFlagsFromString / SetFlagsFromCommandLine semantics:
// - missing values for non-bool flags stop the string BEFORE assignment,
// - bool/int/float/uint conversions write BEFORE trailing-garbage / negated-non-bool / bool=val error checks,
// - unrecognized flags stop the string immediately (remove_flags = false).
inline void ApplyV8FlagsString(std::string_view chunk, V8FlagReplayState& state) {
  size_t pos = 0;
  auto nextToken = [&](std::string_view& tok) -> bool {
    while (pos < chunk.size() && IsFeatureListSpace(chunk[pos])) {
      ++pos;
    }
    if (pos >= chunk.size()) {
      return false;
    }
    const size_t start = pos;
    while (pos < chunk.size() && !IsFeatureListSpace(chunk[pos])) {
      ++pos;
    }
    tok = chunk.substr(start, pos - start);
    return true;
  };
  std::string_view token;
  while (nextToken(token)) {
    if (token == "--") {
      break;
    }
    if (token.empty() || token.front() != '-') {
      continue;
    }
    token.remove_prefix(1);
    if (!token.empty() && token.front() == '-') {
      token.remove_prefix(1);
    }
    bool negated = false;
    if (token.size() >= 2 && token[0] == 'n' && token[1] == 'o') {
      token.remove_prefix(2);
      if (!token.empty() && (token.front() == '-' || token.front() == '_')) {
        token.remove_prefix(1);
      }
      negated = true;
    }
    const size_t eq = token.find('=');
    const bool hasEq = eq != std::string_view::npos;
    const std::string_view eqVal = hasEq ? token.substr(eq + 1) : std::string_view{};
    if (hasEq) {
      token = token.substr(0, eq);
    }
    const std::string norm = NormalizeV8FlagName(token);
    const std::string_view normView(norm);
    const bool isStringFlag = std::binary_search(kV8StringFlags.begin(), kV8StringFlags.end(), normView);
    const bool isFloatFlag =
        !isStringFlag && std::binary_search(kV8FloatFlags.begin(), kV8FloatFlags.end(), normView);
    const bool isIntFlag =
        !isStringFlag && !isFloatFlag && std::binary_search(kV8IntFlags.begin(), kV8IntFlags.end(), normView);
    const bool isUintFlag =
        !isStringFlag && !isFloatFlag && !isIntFlag &&
        (std::binary_search(kV8Uint32Flags.begin(), kV8Uint32Flags.end(), normView) ||
         std::binary_search(kV8Uint64Flags.begin(), kV8Uint64Flags.end(), normView));
    const bool isBoolFlag = !isStringFlag && !isFloatFlag && !isIntFlag && !isUintFlag &&
                            std::binary_search(kV8BoolFlags.begin(), kV8BoolFlags.end(), normView);
    if (isStringFlag || isFloatFlag || isIntFlag || isUintFlag) {
      std::string_view val = eqVal;
      if (!hasEq && !nextToken(val)) {
        // Missing value stops BEFORE the type switch (flags.cc:830-841).
        break;
      }
      if (isIntFlag) {
        std::string valStr(val);
        char* endp = nullptr;
        const int parsed = static_cast<int>(std::strtol(valStr.c_str(), &endp, 10));
        if (norm == "heap_growing_percent") {
          state.heapGrowingPercent = parsed;
        } else if (norm == "sqrt_allocation_limits_factor" ||
                   norm == "sqrt_allocation_limits_slow_factor" ||
                   norm == "sqrt_allocation_limits_minimal_factor") {
          state.explicitSqrtFactors.insert(norm);
        }
        if (negated || !endp || *endp != '\0') {
          break;
        }
      } else if (isUintFlag) {
        std::string valStr(val);
        char* endp = nullptr;
        errno = 0;
        (void)std::strtoll(valStr.c_str(), &endp, 10);
        // V8's TryParseUnsigned sets return_code on out-of-range without breaking unless *endp != '\0' or negated.
        if (negated || !endp || *endp != '\0') {
          break;
        }
      } else if (isFloatFlag) {
        std::string valStr(val);
        char* endp = nullptr;
        (void)std::strtod(valStr.c_str(), &endp);
        if (norm == "sqrt_allocation_limits_min_growing_factor" ||
            norm == "sqrt_allocation_limits_max_growing_factor") {
          state.explicitSqrtFactors.insert(norm);
        }
        if (negated || !endp || *endp != '\0') {
          break;
        }
      } else {
        if (negated) {
          break;
        }
      }
    } else if (isBoolFlag) {
      if (norm == "predictable_gc_schedule") {
        state.predictableOverride = !negated;
      } else if (norm == "sqrt_allocation_limits") {
        state.hasSqrtOverride = true;
      }
      if (hasEq) {
        break;
      }
    } else {
      break;
    }
  }
}

// Mirrors gin/v8_initializer.cc SetV8FlagsFormatted (128-byte buffer limit).
inline void ApplyV8FlagsFormatted(V8FlagReplayState& state, const std::string& formatted) {
  if (formatted.empty() || formatted.size() >= 128) {
    return;
  }
  ApplyV8FlagsString(formatted, state);
}

inline void ApplyV8JsFlags(std::string_view jsFlags, V8FlagReplayState& state) {
  size_t chunkStart = 0;
  while (chunkStart <= jsFlags.size()) {
    const size_t comma = jsFlags.find(',', chunkStart);
    const size_t chunkEnd = comma == std::string_view::npos ? jsFlags.size() : comma;
    const std::string_view chunk = TrimFeatureListEntry(jsFlags.substr(chunkStart, chunkEnd - chunkStart));
    if (!chunk.empty()) {
      ApplyV8FlagsString(chunk, state);
    }
    if (comma == std::string_view::npos) {
      break;
    }
    chunkStart = comma + 1;
  }
}

}  // namespace detail

// Parses a comma-separated --js-flags string using V8's FlagList::SetFlagsFromCommandLine rules per chunk.
inline V8JsFlagAnalysis ParseV8JsFlags(std::string_view jsFlags) {
  detail::V8FlagReplayState state;
  detail::ApplyV8JsFlags(jsFlags, state);
  V8JsFlagAnalysis out;
  out.explicitHeapPercent = state.heapGrowingPercent > 0;
  out.predictableOverride = state.predictableOverride;
  out.hasSqrtOverride = state.hasSqrtOverride;
  return out;
}

// True when a --js-flags string sets V8's fixed heap-growing-percent (--heap-growing-percent=N with N > 0, or
// effective --predictable-gc-schedule which implies heap_growing_percent=30).
inline bool HasHeapGrowingPercentFlag(std::string_view jsFlags) {
  const V8JsFlagAnalysis parsed = ParseV8JsFlags(jsFlags);
  return parsed.explicitHeapPercent || parsed.predictableOverride.value_or(false);
}

// True when a comma-separated enabled-features list names `name` (exact feature name, ignoring parameters/trials).
inline bool FeatureListContains(std::string_view list, std::string_view name) {
  size_t start = 0;
  while (start <= list.size()) {
    const size_t comma = list.find(',', start);
    const size_t end = comma == std::string_view::npos ? list.size() : comma;
    if (FeatureListEntryName(list.substr(start, end - start)) == name) {
      return true;
    }
    if (comma == std::string_view::npos) {
      break;
    }
    start = comma + 1;
  }
  return false;
}

// True when a comma-separated disabled-features list names `name` (splitting only at `<`, keeping `.` and `:` literal).
inline bool DisabledFeatureListContains(std::string_view list, std::string_view name) {
  size_t start = 0;
  while (start <= list.size()) {
    const size_t comma = list.find(',', start);
    const size_t end = comma == std::string_view::npos ? list.size() : comma;
    if (DisabledFeatureListEntryName(list.substr(start, end - start)) == name) {
      return true;
    }
    if (comma == std::string_view::npos) {
      break;
    }
    start = comma + 1;
  }
  return false;
}

// Effective Chromium FeatureList::InitFromCommandLine override state for `name`:
// disabled entries register before enabled entries, first entry wins, and a leading `*` selects kUseDefault.
enum class FeatureOverrideState : uint8_t { kNotListed, kUseDefault, kDisabled, kEnabled };

inline FeatureOverrideState EffectiveFeatureOverride(std::string_view enabledList, std::string_view disabledList,
                                                     std::string_view name) {
  auto scan = [&](std::string_view list, bool isDisableList,
                  FeatureOverrideState normalState) -> std::optional<FeatureOverrideState> {
    size_t start = 0;
    while (start <= list.size()) {
      const size_t comma = list.find(',', start);
      const size_t end = comma == std::string_view::npos ? list.size() : comma;
      const std::string_view entry = TrimFeatureListEntry(list.substr(start, end - start));
      if (!entry.empty()) {
        const std::string entryName = isDisableList ? DisabledFeatureListEntryName(entry) : FeatureListEntryName(entry);
        if (entryName == name) {
          return entry.front() == '*' ? FeatureOverrideState::kUseDefault : normalState;
        }
      }
      if (comma == std::string_view::npos) {
        break;
      }
      start = comma + 1;
    }
    return std::nullopt;
  };
  if (const auto d = scan(disabledList, /*isDisableList=*/true, FeatureOverrideState::kDisabled)) {
    return *d;
  }
  if (const auto e = scan(enabledList, /*isDisableList=*/false, FeatureOverrideState::kEnabled)) {
    return *e;
  }
  return FeatureOverrideState::kNotListed;
}

// Single-pass analysis of V8 heap-growth and sqrt-allocation-limits overrides across --enable-features,
// --disable-features, --force-fieldtrials, --force-fieldtrial-params, and --js-flags, matching Chromium 158's
// VariationsCommandLine -> FeatureList::InitFromCommandLine -> gin::V8FeatureVisitor (exact formatted flag replay in
// alphabetical feature and param order) -> V8Initializer::SetFlags (--js-flags last) sequence.
inline V8HeapFlagAnalysis AnalyzeV8HeapFlags(std::string_view featureList, std::string_view disabledList = "",
                                             std::string_view cefDisabledList = "",
                                             std::string_view forceFieldTrials = "",
                                             std::string_view forceFieldTrialParams = "",
                                             std::string_view jsFlags = "") {
  enum class OverrideKind : uint8_t { kUseDefault, kDisabled, kEnabled };
  struct V8FeatureOverride {
    OverrideKind kind = OverrideKind::kUseDefault;
    std::string study;
  };
  std::map<std::string, V8FeatureOverride> v8Overrides;
  auto registerDisabledList = [&](std::string_view list) {
    size_t start = 0;
    while (start <= list.size()) {
      const size_t comma = list.find(',', start);
      const size_t end = comma == std::string_view::npos ? list.size() : comma;
      const std::string_view entry = TrimFeatureListEntry(list.substr(start, end - start));
      if (!entry.empty()) {
        const bool useDefault = entry.front() == '*';
        const std::string name = DisabledFeatureListEntryName(entry);
        if (name.rfind("V8Flag_", 0) == 0) {
          v8Overrides.try_emplace(
              name, V8FeatureOverride{useDefault ? OverrideKind::kUseDefault : OverrideKind::kDisabled, ""});
        }
      }
      if (comma == std::string_view::npos) {
        break;
      }
      start = comma + 1;
    }
  };
  registerDisabledList(disabledList);
  registerDisabledList(cefDisabledList);

  using ParamMap = std::map<std::string, std::string>;
  auto parseRawParams = [](std::string_view params, ParamMap& outMap) -> bool {
    outMap.clear();
    if (params.empty()) {
      return true;
    }
    size_t p = 0;
    size_t partCount = 0;
    std::string curKey;
    while (p <= params.size()) {
      const size_t slash = params.find('/', p);
      const size_t segEnd = slash == std::string_view::npos ? params.size() : slash;
      const std::string_view seg = TrimFeatureListEntry(params.substr(p, segEnd - p));
      if ((partCount % 2) == 0) {
        curKey = detail::UnescapeFieldTrialValue(seg);
      } else {
        outMap[curKey] = detail::UnescapeFieldTrialValue(seg);
      }
      ++partCount;
      if (slash == std::string_view::npos) {
        break;
      }
      p = slash + 1;
    }
    return (partCount % 2) == 0;
  };

  // Step 1: --force-fieldtrial-params (registered before --force-fieldtrials activates *Trial entries).
  std::map<std::pair<std::string, std::string>, ParamMap> trialParams;
  if (!forceFieldTrialParams.empty()) {
    size_t p = 0;
    while (p <= forceFieldTrialParams.size()) {
      const size_t comma = forceFieldTrialParams.find(',', p);
      const size_t eEnd = comma == std::string_view::npos ? forceFieldTrialParams.size() : comma;
      const std::string_view spec = TrimFeatureListEntry(forceFieldTrialParams.substr(p, eEnd - p));
      const size_t colon = spec.find(':');
      if (colon == std::string_view::npos || spec.find(':', colon + 1) != std::string_view::npos) {
        break;
      }
      const std::string_view head = TrimFeatureListEntry(spec.substr(0, colon));
      const size_t dot = head.find('.');
      if (dot == std::string_view::npos || head.find('.', dot + 1) != std::string_view::npos) {
        break;
      }
      ParamMap parsedParams;
      if (!parseRawParams(TrimFeatureListEntry(spec.substr(colon + 1)), parsedParams)) {
        break;
      }
      std::string t = detail::UnescapeFieldTrialValue(TrimFeatureListEntry(head.substr(0, dot)));
      std::string g = detail::UnescapeFieldTrialValue(TrimFeatureListEntry(head.substr(dot + 1)));
      if (!trialParams.emplace(std::make_pair(std::move(t), std::move(g)), std::move(parsedParams)).second) {
        break;
      }
      if (comma == std::string_view::npos) {
        break;
      }
      p = comma + 1;
    }
  }

  // Step 2: --force-fieldtrials (creates trials and records *-activated trials that reject later inline params).
  std::map<std::string, std::string> activeGroups;
  std::set<std::string> activatedTrials;
  if (!forceFieldTrials.empty()) {
    detail::ApplyFieldTrialsString(forceFieldTrials, activeGroups, &activatedTrials);
  }

  // Step 3: --enable-features (ParseEnableFeatures -> inline params -> inline trials -> RegisterOverrides).
  {
    std::vector<detail::ParsedEnableEntry> v8Enabled;
    std::string inlineTrialsJoined;
    std::vector<std::tuple<std::string, std::string, std::string_view>> inlineParams;
    bool enableListValid = true;
    size_t start = 0;
    while (start <= featureList.size()) {
      const size_t comma = featureList.find(',', start);
      const size_t end = comma == std::string_view::npos ? featureList.size() : comma;
      const std::string_view entry = TrimFeatureListEntry(featureList.substr(start, end - start));
      if (!entry.empty()) {
        detail::ParsedEnableEntry parsed = detail::ParseEnableFeatureEntry(entry);
        if (!parsed.valid) {
          enableListValid = false;
          break;
        }
        if (!parsed.params.empty()) {
          if (!inlineTrialsJoined.empty()) {
            inlineTrialsJoined.push_back('/');
          }
          inlineTrialsJoined.append(parsed.study);
          inlineTrialsJoined.push_back('/');
          inlineTrialsJoined.append(parsed.group);
          inlineParams.emplace_back(parsed.study, parsed.group, parsed.params);
        }
        if (!parsed.rawName.empty()) {
          const bool useDefault = parsed.rawName.front() == '*';
          const std::string_view cleanName =
              useDefault ? std::string_view(parsed.rawName).substr(1) : std::string_view(parsed.rawName);
          if (cleanName.rfind("V8Flag_", 0) == 0) {
            v8Enabled.push_back(std::move(parsed));
          }
        }
      }
      if (comma == std::string_view::npos) {
        break;
      }
      start = comma + 1;
    }
    if (enableListValid) {
      for (const auto& [study, group, params] : inlineParams) {
        std::string decodedStudy = detail::UnescapeFieldTrialValue(study);
        std::string decodedGroup = detail::UnescapeFieldTrialValue(group);
        if (activatedTrials.count(decodedStudy) != 0) {
          break;
        }
        ParamMap parsedParams;
        if (!parseRawParams(params, parsedParams) ||
            !trialParams.emplace(std::make_pair(std::move(decodedStudy), std::move(decodedGroup)),
                                 std::move(parsedParams))
                 .second) {
          break;
        }
      }
      if (!inlineTrialsJoined.empty()) {
        detail::ApplyFieldTrialsString(inlineTrialsJoined, activeGroups, &activatedTrials);
      }
      for (detail::ParsedEnableEntry& parsed : v8Enabled) {
        const bool useDefault = parsed.rawName.front() == '*';
        std::string key = useDefault ? parsed.rawName.substr(1) : parsed.rawName;
        v8Overrides.try_emplace(
            std::move(key),
            V8FeatureOverride{useDefault ? OverrideKind::kUseDefault : OverrideKind::kEnabled, std::move(parsed.study)});
      }
    }
  }

  // Step 4: Replay exact gin::V8FeatureVisitor formatted flags in alphabetical feature_name and param order.
  detail::V8FlagReplayState state;
  for (const auto& [featureName, ov] : v8Overrides) {
    if (ov.kind == OverrideKind::kUseDefault) {
      continue;
    }
    const std::string flagName = featureName.substr(7);
    if (ov.kind == OverrideKind::kDisabled) {
      detail::ApplyV8FlagsFormatted(state, "--no-" + flagName);
      continue;
    }
    const ParamMap* params = nullptr;
    if (!ov.study.empty()) {
      const auto groupIt = activeGroups.find(ov.study);
      if (groupIt != activeGroups.end()) {
        const auto paramIt = trialParams.find(std::make_pair(ov.study, groupIt->second));
        if (paramIt != trialParams.end()) {
          params = &paramIt->second;
        }
      }
    }
    if (params && !params->empty()) {
      auto it = params->begin();
      if (it->first == "V8FlagParam") {
        detail::ApplyV8FlagsFormatted(state, "--" + flagName + "=" + it->second);
        ++it;
      } else {
        detail::ApplyV8FlagsFormatted(state, "--" + flagName);
      }
      for (; it != params->end(); ++it) {
        detail::ApplyV8FlagsFormatted(state, "--" + it->first + "=" + it->second);
      }
    } else {
      detail::ApplyV8FlagsFormatted(state, "--" + flagName);
    }
  }

  // Step 5: --js-flags runs after feature flag overrides in gin::V8Initializer::Initialize.
  detail::ApplyV8JsFlags(jsFlags, state);
  V8HeapFlagAnalysis out;
  out.hasHeapGrowingPercent = state.heapGrowingPercent > 0 || state.predictableOverride.value_or(false);
  out.hasSqrtOverride = state.hasSqrtOverride;
  out.explicitSqrtFactors = std::move(state.explicitSqrtFactors);
  return out;
}

// True when an enabled-features list sets V8 flag `canonicalFlagSuffix` (matching `-` / `_` spelling, optional `=val`,
// optional `no_` prefix when `matchNegated` is true, or a matching param on any enabled `V8Flag_` entry or its active
// field trial from `--force-fieldtrials` + `--force-fieldtrial-params` or inline `:params`), unless disabled or
// `*`-prefixed use-default.
inline bool HasV8FlagFeatureSetting(std::string_view featureList, std::string_view canonicalFlagSuffix,
                                    bool matchNegated = false, std::string_view disabledList = "",
                                    std::string_view cefDisabledList = "", std::string_view forceFieldTrials = "",
                                    std::string_view forceFieldTrialParams = "") {
  std::set<std::string> disabledV8;
  auto collectDisabledV8 = [&](std::string_view list) {
    size_t start = 0;
    while (start <= list.size()) {
      const size_t comma = list.find(',', start);
      const size_t end = comma == std::string_view::npos ? list.size() : comma;
      const std::string_view entry = TrimFeatureListEntry(list.substr(start, end - start));
      if (!entry.empty()) {
        const std::string name = DisabledFeatureListEntryName(entry);
        if (name.rfind("V8Flag_", 0) == 0) {
          disabledV8.insert(name);
        }
      }
      if (comma == std::string_view::npos) {
        break;
      }
      start = comma + 1;
    }
  };
  collectDisabledV8(disabledList);
  collectDisabledV8(cefDisabledList);

  std::map<std::pair<std::string, std::string>, bool> trialParamsMatch;
  auto parseParamsMatch = [&](std::string_view params, bool& matchedOut) -> bool {
    matchedOut = false;
    return detail::ParseFieldTrialParamList(params, [&](const std::string& normKey) {
      if (detail::MatchesNormalizedV8Flag(normKey, canonicalFlagSuffix, matchNegated)) {
        matchedOut = true;
      }
    });
  };
  if (!forceFieldTrialParams.empty()) {
    size_t p = 0;
    while (p <= forceFieldTrialParams.size()) {
      const size_t comma = forceFieldTrialParams.find(',', p);
      const size_t eEnd = comma == std::string_view::npos ? forceFieldTrialParams.size() : comma;
      const std::string_view spec = TrimFeatureListEntry(forceFieldTrialParams.substr(p, eEnd - p));
      const size_t colon = spec.find(':');
      if (colon == std::string_view::npos || spec.find(':', colon + 1) != std::string_view::npos) {
        break;
      }
      const std::string_view head = TrimFeatureListEntry(spec.substr(0, colon));
      const size_t dot = head.find('.');
      if (dot == std::string_view::npos || head.find('.', dot + 1) != std::string_view::npos) {
        break;
      }
      bool matched = false;
      if (!parseParamsMatch(TrimFeatureListEntry(spec.substr(colon + 1)), matched)) {
        break;
      }
      std::string t = detail::UnescapeFieldTrialValue(TrimFeatureListEntry(head.substr(0, dot)));
      std::string g = detail::UnescapeFieldTrialValue(TrimFeatureListEntry(head.substr(dot + 1)));
      if (!trialParamsMatch.emplace(std::make_pair(std::move(t), std::move(g)), matched).second) {
        break;
      }
      if (comma == std::string_view::npos) {
        break;
      }
      p = comma + 1;
    }
  }
  std::map<std::string, std::string> activeGroups;
  std::set<std::string> activatedTrials;
  if (!forceFieldTrials.empty()) {
    detail::ApplyFieldTrialsString(forceFieldTrials, activeGroups, &activatedTrials);
  }

  std::vector<detail::ParsedEnableEntry> v8Enabled;
  std::string inlineTrialsJoined;
  std::vector<std::tuple<std::string, std::string, std::string_view>> inlineParams;
  {
    size_t start = 0;
    while (start <= featureList.size()) {
      const size_t comma = featureList.find(',', start);
      const size_t end = comma == std::string_view::npos ? featureList.size() : comma;
      const std::string_view entry = TrimFeatureListEntry(featureList.substr(start, end - start));
      if (!entry.empty()) {
        detail::ParsedEnableEntry parsed = detail::ParseEnableFeatureEntry(entry);
        if (!parsed.valid) {
          return false;
        }
        if (!parsed.params.empty()) {
          if (!inlineTrialsJoined.empty()) {
            inlineTrialsJoined.push_back('/');
          }
          inlineTrialsJoined.append(parsed.study);
          inlineTrialsJoined.push_back('/');
          inlineTrialsJoined.append(parsed.group);
          inlineParams.emplace_back(parsed.study, parsed.group, parsed.params);
        }
        if (!parsed.rawName.empty() && parsed.rawName.front() != '*' && parsed.rawName.rfind("V8Flag_", 0) == 0) {
          v8Enabled.push_back(std::move(parsed));
        }
      }
      if (comma == std::string_view::npos) {
        break;
      }
      start = comma + 1;
    }
  }
  for (const auto& [study, group, params] : inlineParams) {
    std::string decodedStudy = detail::UnescapeFieldTrialValue(study);
    std::string decodedGroup = detail::UnescapeFieldTrialValue(group);
    if (activatedTrials.count(decodedStudy) != 0) {
      break;
    }
    bool matched = false;
    if (!parseParamsMatch(params, matched) ||
        !trialParamsMatch.emplace(std::make_pair(std::move(decodedStudy), std::move(decodedGroup)), matched).second) {
      break;
    }
  }
  if (!inlineTrialsJoined.empty()) {
    detail::ApplyFieldTrialsString(inlineTrialsJoined, activeGroups, &activatedTrials);
  }

  std::set<std::string_view> seenEnabledV8;
  for (const detail::ParsedEnableEntry& parsed : v8Enabled) {
    if (!disabledV8.empty() && disabledV8.count(parsed.rawName) != 0) {
      continue;
    }
    if (!seenEnabledV8.insert(parsed.rawName).second) {
      continue;
    }
    const std::string suffix = detail::NormalizeV8FlagName(std::string_view(parsed.rawName).substr(7));
    const size_t eq = suffix.find('=');
    const std::string_view flagBase =
        eq == std::string_view::npos ? std::string_view(suffix) : std::string_view(suffix).substr(0, eq);
    if (detail::MatchesNormalizedV8Flag(flagBase, canonicalFlagSuffix, matchNegated)) {
      return true;
    }
    if (!parsed.study.empty()) {
      const auto groupIt = activeGroups.find(parsed.study);
      if (groupIt != activeGroups.end()) {
        const auto paramIt = trialParamsMatch.find(std::make_pair(parsed.study, groupIt->second));
        if (paramIt != trialParamsMatch.end() && paramIt->second) {
          return true;
        }
      }
    }
  }
  return false;
}

// True when an enabled-features list sets V8's fixed heap-growing-percent via either `V8Flag_heap_growing_percent` /
// `V8Flag_heap-growing-percent`, `V8Flag_predictable_gc_schedule`, a matching parameter on any `V8Flag_` entry,
// or an active field trial bound to an enabled `V8Flag_` entry (unless disabled or `*`-prefixed use-default).
inline bool HasHeapGrowingPercentFeature(std::string_view featureList, std::string_view disabledList = "",
                                         std::string_view cefDisabledList = "",
                                         std::string_view forceFieldTrials = "",
                                         std::string_view forceFieldTrialParams = "") {
  return AnalyzeV8HeapFlags(featureList, disabledList, cefDisabledList, forceFieldTrials, forceFieldTrialParams)
      .hasHeapGrowingPercent;
}

// True when an enabled or disabled feature list names any V8Flag_ spelling whose suffix normalizes (`-` -> `_`,
// ignoring `=value` on enabled entries) to `canonicalFlagSuffix`, e.g. `V8Flag_sqrt-allocation-limits` or
// `V8Flag_sqrt_allocation_limits`. Ignores `*`-prefixed use-default entries.
inline bool HasV8FlagFeatureOverride(std::string_view list, std::string_view canonicalFlagSuffix, bool isDisableList) {
  size_t start = 0;
  while (start <= list.size()) {
    const size_t comma = list.find(',', start);
    const size_t end = comma == std::string_view::npos ? list.size() : comma;
    const std::string_view entry = TrimFeatureListEntry(list.substr(start, end - start));
    if (!entry.empty() && entry.front() != '*') {
      const std::string name = isDisableList ? DisabledFeatureListEntryName(entry) : FeatureListEntryName(entry);
      if (name.rfind("V8Flag_", 0) == 0) {
        std::string suffix(std::string_view(name).substr(7));
        std::replace(suffix.begin(), suffix.end(), '-', '_');
        if (!isDisableList) {
          const size_t eq = suffix.find('=');
          if (eq != std::string::npos) {
            suffix.resize(eq);
          }
          if (suffix.rfind("no", 0) == 0) {
            std::string_view rest = std::string_view(suffix).substr(2);
            if (!rest.empty() && rest.front() == '_') {
              rest.remove_prefix(1);
            }
            if (rest == canonicalFlagSuffix) {
              return true;
            }
          }
        }
        if (suffix == canonicalFlagSuffix) {
          return true;
        }
      }
    }
    if (comma == std::string_view::npos) {
      break;
    }
    start = comma + 1;
  }
  return false;
}

// Per-feature guards for Chromium 158 performance defaults: preserve an explicit caller V8 heap-growing-percent
// override and avoid OnlyUseWindowResizeHelperOnResize when AsyncLiveResize is disabled.
inline bool ShouldEnable158PerfFeature(std::string_view name, bool callerFixedHeapGrowth,
                                       bool asyncLiveResizeDisabled) {
  if (callerFixedHeapGrowth && name == "V8Flag_sqrt_allocation_limits") {
    return false;
  }
  if (asyncLiveResizeDisabled && name == "OnlyUseWindowResizeHelperOnResize") {
    return false;
  }
  return true;
}

// Effective boolean state for a feature given its override state and Chromium's shipped default.
inline bool EffectiveFeatureBool(FeatureOverrideState state, bool defaultOn) {
  switch (state) {
    case FeatureOverrideState::kEnabled:
      return true;
    case FeatureOverrideState::kDisabled:
      return false;
    case FeatureOverrideState::kUseDefault:
    case FeatureOverrideState::kNotListed:
      return defaultOn;
  }
  return defaultOn;
}

// True when either feature in Chromium's HTTP-cache zstd pair is explicitly disabled or starred to keep an OFF default,
// so auto-enable loops (157 compatibility or 158 perf defaults) must skip both rather than enabling one half alone.
inline bool IsZstdPairBlockedFromAutoEnable(std::string_view mergedEnabled,
                                            std::string_view mergedDisabled,
                                            bool zstdDefaultOn) {
  for (const char* feat : {"HttpCacheZstdDecompression", "HttpCacheZstdCompression"}) {
    const FeatureOverrideState state = EffectiveFeatureOverride(mergedEnabled, mergedDisabled, feat);
    if (state == FeatureOverrideState::kDisabled ||
        (state == FeatureOverrideState::kUseDefault && !zstdDefaultOn)) {
      return true;
    }
  }
  return false;
}

// Appends Chromium 158 macOS performance defaults to `enabled`, respecting caller disables, `*`-prefixed use-default
// entries (e.g. `--disable-features=*AsyncLiveResize` leaves AsyncLiveResize at its Mac enabled default so
// OnlyUseWindowResizeHelperOnResize still activates), explicit V8 heap-growing-percent / sqrt_allocation_limits
// overrides, and existing enabled entries.
inline std::string Append158PerfFeatures(std::string enabled, std::string_view cefEnabled, std::string_view disabled,
                                         std::string_view cefDisabled, std::string_view forceTrials,
                                         std::string_view forceTrialParams, std::string_view combinedJSFlags,
                                         const std::vector<const char*>& perfFeatures) {
  auto isDisabledOrUseDefault = [&](std::string_view name) {
    return DisabledFeatureListContains(disabled, name) ||
           (name != "KillOnInvalidNavigationHeaders" && DisabledFeatureListContains(cefDisabled, name));
  };
  const std::string baseEnabled = MergeFeatureList(cefEnabled, enabled);
  const std::string effectiveDisabled =
      MergeFeatureList(cefDisabled, disabled, {"KillOnInvalidNavigationHeaders"}, /*isDisableList=*/true);
  const bool asyncLiveResizeDisabled =
      EffectiveFeatureOverride(baseEnabled, effectiveDisabled, "AsyncLiveResize") == FeatureOverrideState::kDisabled;
  const bool zstdPairBlocked =
      IsZstdPairBlockedFromAutoEnable(baseEnabled, effectiveDisabled, /*zstdDefaultOn=*/false);
  const char* sqrtAllocationLimitsFeature = nullptr;
  for (const char* feature : perfFeatures) {
    const std::string_view fv(feature);
    const std::string_view name = fv.substr(0, fv.find(':'));
    if (name == "V8Flag_sqrt_allocation_limits") {
      sqrtAllocationLimitsFeature = feature;
      continue;
    }
    if (!ShouldEnable158PerfFeature(name, false, asyncLiveResizeDisabled)) {
      continue;
    }
    if (zstdPairBlocked &&
        (name == "HttpCacheZstdDecompression" || name == "HttpCacheZstdCompression")) {
      continue;
    }
    if (!isDisabledOrUseDefault(name) && !FeatureListContains(enabled, name) && !FeatureListContains(cefEnabled, name)) {
      enabled += std::string(enabled.empty() ? "" : ",") + feature;
    }
  }
  const std::string effectiveEnabled = MergeFeatureList(cefEnabled, enabled);
  const V8HeapFlagAnalysis v8HeapFlags =
      AnalyzeV8HeapFlags(effectiveEnabled, effectiveDisabled, "", forceTrials, forceTrialParams, combinedJSFlags);
  if (sqrtAllocationLimitsFeature &&
      ShouldEnable158PerfFeature("V8Flag_sqrt_allocation_limits",
                                 v8HeapFlags.hasHeapGrowingPercent || v8HeapFlags.hasSqrtOverride,
                                 asyncLiveResizeDisabled) &&
      !isDisabledOrUseDefault("V8Flag_sqrt_allocation_limits") &&
      !FeatureListContains(enabled, "V8Flag_sqrt_allocation_limits") &&
      !FeatureListContains(cefEnabled, "V8Flag_sqrt_allocation_limits")) {
    std::string entry(sqrtAllocationLimitsFeature);
    if (!v8HeapFlags.explicitSqrtFactors.empty()) {
      const size_t colon = entry.find(':');
      if (colon != std::string::npos) {
        const std::string_view head = std::string_view(entry).substr(0, colon);
        const std::string_view params = std::string_view(entry).substr(colon + 1);
        std::string filteredParams;
        size_t pos = 0;
        while (pos <= params.size()) {
          const size_t slash1 = params.find('/', pos);
          if (slash1 == std::string_view::npos) {
            break;
          }
          const size_t slash2 = params.find('/', slash1 + 1);
          const size_t valEnd = slash2 == std::string_view::npos ? params.size() : slash2;
          const std::string_view key = params.substr(pos, slash1 - pos);
          const std::string_view val = params.substr(slash1 + 1, valEnd - slash1 - 1);
          if (v8HeapFlags.explicitSqrtFactors.count(detail::NormalizeV8FlagName(key)) == 0) {
            if (!filteredParams.empty()) {
              filteredParams += '/';
            }
            filteredParams.append(key);
            filteredParams += '/';
            filteredParams.append(val);
          }
          if (slash2 == std::string_view::npos) {
            break;
          }
          pos = slash2 + 1;
        }
        entry = std::string(head);
        if (!filteredParams.empty()) {
          entry += ':';
          entry += filteredParams;
        }
      }
    }
    enabled += std::string(enabled.empty() ? "" : ",") + entry;
  }
  return enabled;
}

struct ChromiumMemoryOptions {
  bool disableAngle = false;
  bool disableSubframePA = false;
  bool disableBackForwardCacheTuning = false;
  bool disableSpareRendererReclaim = false;
  bool evictHiddenBackForwardCache = false;
};

inline std::string AppendChromiumMemoryFeatures(std::string enabled, std::string_view cefEnabled,
                                                std::string_view disabled, std::string_view cefDisabled,
                                                int chromiumMajor, uint64_t physicalMemoryBytes,
                                                bool subframePACacheSupported, ChromiumMemoryOptions options) {
  if (chromiumMajor < 158) {
    return enabled;
  }
  auto isDisabled = [&](std::string_view name) {
    return DisabledFeatureListContains(disabled, name) || DisabledFeatureListContains(cefDisabled, name);
  };
  auto append = [&](std::string_view entry) {
    const auto name = FeatureListEntryName(entry);
    if (isDisabled(name) || FeatureListContains(enabled, name) || FeatureListContains(cefEnabled, name)) {
      return;
    }
    if (!enabled.empty()) {
      enabled += ',';
    }
    enabled += entry;
  };
  if (!options.disableAngle) {
    append("ANGLEPurgeableBufferPool");
    append("ANGLETrimMemoryOnIdle");
  }
  // HeapVectorPromptlyFree is already on in Chromium 158. Leave an explicit disable available for A/B.
  constexpr uint64_t kLowMemoryBytes = 8ULL << 30;
  if (physicalMemoryBytes == 0 || physicalMemoryBytes > kLowMemoryBytes) {
    return enabled;
  }
  if (subframePACacheSupported && !options.disableSubframePA) {
    append("LowerPAMemoryLimitForNonMainRenderers");
  }
  if (!options.disableBackForwardCacheTuning && !isDisabled("BackForwardCache")) {
    // Keep one eligible entry per tab under moderate pressure. Hidden-tab eviction is an opt-in experiment.
    append("BackForwardCacheSize:cache_size/2");
    append("BackForwardCacheTimeToLiveControl:time_to_live_seconds/120");
    std::string pressurePolicy = "BFCachePerformanceManagerPolicy:foreground_cache_size_on_moderate_pressure/1/"
                                 "background_cache_size_on_moderate_pressure/";
    pressurePolicy += options.evictHiddenBackForwardCache ? '0' : '1';
    append(pressurePolicy);
  }
  if (!options.disableSpareRendererReclaim) {
    append("KillSpareRenderOnMemoryPressure");
  }
  return enabled;
}

// Pre-158 compatibility guard (Chromium 156, where both HttpCacheZstd* features default OFF): resolve the pair from
// both final feature lists and version defaults so disabling or starring either zstd feature in --enable-features or
// --disable-features skips both and never turns compression on while decompression remains off.
inline bool ShouldSkip157CompatFeature(std::string_view name, std::string_view cefEnabled,
                                       std::string_view enabled, std::string_view cefDisabled,
                                       std::string_view disabled, bool zstdDefaultOn = false) {
  auto listedOff = [&](std::string_view feat) {
    return DisabledFeatureListContains(disabled, feat) ||
           (feat != "KillOnInvalidNavigationHeaders" && DisabledFeatureListContains(cefDisabled, feat));
  };
  if (listedOff(name)) {
    return true;
  }
  if (name == "HttpCacheZstdDecompression" || name == "HttpCacheZstdCompression") {
    const std::string mergedEnabled = MergeFeatureList(cefEnabled, enabled);
    const std::string mergedDisabled =
        MergeFeatureList(cefDisabled, disabled, {"KillOnInvalidNavigationHeaders"}, /*isDisableList=*/true);
    return IsZstdPairBlockedFromAutoEnable(mergedEnabled, mergedDisabled, zstdDefaultOn);
  }
  return false;
}

// Keeps Chromium's HttpCacheZstdDecompression / HttpCacheZstdCompression pair aligned across the final merged feature
// lists: if either feature is effectively disabled (`kDisabled`), or compression would be effectively ON while
// decompression is effectively OFF given `zstdDefaultOn`, forces both disabled in `mergedDisabled`.
inline std::string EnforceZstdDisablePairing(std::string mergedDisabled,
                                             std::string_view mergedEnabled = "",
                                             bool zstdDefaultOn = false) {
  const FeatureOverrideState decompState =
      EffectiveFeatureOverride(mergedEnabled, mergedDisabled, "HttpCacheZstdDecompression");
  const FeatureOverrideState compState =
      EffectiveFeatureOverride(mergedEnabled, mergedDisabled, "HttpCacheZstdCompression");
  const bool decompOn = EffectiveFeatureBool(decompState, zstdDefaultOn);
  const bool compOn = EffectiveFeatureBool(compState, zstdDefaultOn);
  if (decompState != FeatureOverrideState::kDisabled && compState != FeatureOverrideState::kDisabled &&
      !(compOn && !decompOn)) {
    return mergedDisabled;
  }
  const auto forceDisabled = [](std::string& list, std::string_view target) {
    if (EffectiveFeatureOverride("", list, target) == FeatureOverrideState::kDisabled) {
      return;
    }
    std::string rebuilt;
    bool replaced = false;
    size_t start = 0;
    while (true) {
      const size_t comma = list.find(',', start);
      const size_t end = comma == std::string::npos ? list.size() : comma;
      std::string_view entry = TrimFeatureListEntry(std::string_view(list).substr(start, end - start));
      if (!entry.empty()) {
        if (!replaced && DisabledFeatureListEntryName(entry) == target && entry.front() == '*') {
          entry.remove_prefix(1);
          replaced = true;
        }
        if (!rebuilt.empty()) {
          rebuilt += ',';
        }
        rebuilt.append(entry);
      }
      if (comma == std::string::npos) {
        break;
      }
      start = comma + 1;
    }
    if (!replaced) {
      if (!rebuilt.empty()) {
        rebuilt += ',';
      }
      rebuilt.append(target);
    }
    list = std::move(rebuilt);
  };
  forceDisabled(mergedDisabled, "HttpCacheZstdDecompression");
  forceDisabled(mergedDisabled, "HttpCacheZstdCompression");
  return mergedDisabled;
}

// Pre-merge helper for Dew's `disabled` list before 157/158 feature selection: ensures a missing zstd companion is
// added to `disabled` so neither feature gets appended to `--enable-features`. Call `EnforceZstdDisablePairing` on the
// final CEF-first merged `--disable-features` list as well so any starred `*` companion entry in `cefDisabled` or
// `disabled` is rewritten to an effective disable.
inline std::string ApplyZstdDisablePairing(std::string disabled, std::string_view cefDisabled) {
  const std::string effectiveDisabled =
      MergeFeatureList(cefDisabled, disabled, {"KillOnInvalidNavigationHeaders"}, /*isDisableList=*/true);
  const bool zstdDecompDisabled =
      EffectiveFeatureOverride("", effectiveDisabled, "HttpCacheZstdDecompression") == FeatureOverrideState::kDisabled;
  const bool zstdCompDisabled =
      EffectiveFeatureOverride("", effectiveDisabled, "HttpCacheZstdCompression") == FeatureOverrideState::kDisabled;
  if (zstdDecompDisabled || zstdCompDisabled) {
    for (const char* zstd : {"HttpCacheZstdDecompression", "HttpCacheZstdCompression"}) {
      if (!DisabledFeatureListContains(effectiveDisabled, zstd)) {
        disabled += std::string(disabled.empty() ? "" : ",") + zstd;
      }
    }
  }
  return disabled;
}

// Non-performance compatibility disables on Chromium 158+: deprecated privacy/ad APIs disabled in Chrome 158 Stable,
// plus Chromium 158's emergency XML parser rollback (bounded to major 158 so later Chromium versions keep their own
// default). Kept outside DEW_ENGINE_NO_158_PERF so performance A/B runs never alter XML parsing or privacy APIs.
inline std::vector<const char*> Chromium158CompatibilityDisabledFeatures(int chromiumMajor) {
  if (chromiumMajor < 158) {
    return {};
  }
  if (chromiumMajor == 158) {
    return {"XMLRustForNonXslt", "ConversionMeasurement", "FencedFrames", "BrowsingTopics"};
  }
  return {"ConversionMeasurement", "FencedFrames", "BrowsingTopics"};
}

}  // namespace dew
