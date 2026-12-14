#include <maplibre_native_c.h>

// Dart resolves mln_* through dlsym on the app image
// (DynamicLibrary.process()). The C API is linked as a static archive, so any
// function the linker considers unused is dead-stripped and dlsym returns
// null. This table references every symbol the Dart bindings call, keeping
// them alive through the app link.
//
// It must list exactly ffigen.yaml's functions: test/symbol_keeper_test.dart
// fails when the two differ. Until 2026-12 it held 18 of the 42, and the
// offline and ambient-cache calls failed in every release build with
// "Failed to lookup symbol".
__attribute__((used)) void* const mln_ffi_symbol_keeper[] = {
  (void*)mln_c_version,
  (void*)mln_supported_render_backend_mask,
  (void*)mln_runtime_options_default,
  (void*)mln_runtime_create,
  (void*)mln_runtime_destroy,
  (void*)mln_runtime_run_once,
  (void*)mln_runtime_poll_event,
  (void*)mln_map_options_default,
  (void*)mln_map_create,
  (void*)mln_map_destroy,
  (void*)mln_map_set_style_url,
  (void*)mln_map_request_repaint,
  (void*)mln_camera_options_default,
  (void*)mln_map_jump_to,
  (void*)mln_metal_borrowed_texture_descriptor_default,
  (void*)mln_metal_borrowed_texture_attach,
  (void*)mln_render_session_render_update,
  (void*)mln_render_session_clear_data,
  (void*)mln_render_session_destroy,
  (void*)mln_network_status_get,
  (void*)mln_network_status_set,
  (void*)mln_runtime_run_ambient_cache_operation_start,
  (void*)mln_runtime_offline_operation_discard,
  (void*)mln_runtime_offline_region_create_start,
  (void*)mln_runtime_offline_region_create_take_result,
  (void*)mln_runtime_offline_region_get_start,
  (void*)mln_runtime_offline_region_get_take_result,
  (void*)mln_runtime_offline_regions_list_start,
  (void*)mln_runtime_offline_regions_list_take_result,
  (void*)mln_runtime_offline_region_update_metadata_start,
  (void*)mln_runtime_offline_region_update_metadata_take_result,
  (void*)mln_runtime_offline_region_get_status_start,
  (void*)mln_runtime_offline_region_get_status_take_result,
  (void*)mln_runtime_offline_region_set_observed_start,
  (void*)mln_runtime_offline_region_set_download_state_start,
  (void*)mln_runtime_offline_region_invalidate_start,
  (void*)mln_runtime_offline_region_delete_start,
  (void*)mln_offline_region_snapshot_get,
  (void*)mln_offline_region_snapshot_destroy,
  (void*)mln_offline_region_list_count,
  (void*)mln_offline_region_list_get,
  (void*)mln_offline_region_list_destroy,
};
