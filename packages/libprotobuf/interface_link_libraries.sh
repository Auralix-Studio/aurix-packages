#!/bin/sh

# Aurix: el abseil publicado se compiló con libandroid-execinfo a la vista y absl_stacktrace.pc menciona libexecinfo.so,
# aunque ninguna biblioteca lo usa. Sin quitarlo, enlazar falla donde ese paquete no está instalado.
libs=$($PKG_CONFIG --libs \
	absl_check \
	absl_log \
	absl_algorithm \
	absl_base \
	absl_bind_front \
	absl_bits \
	absl_btree \
	absl_cleanup \
	absl_cord \
	absl_core_headers \
	absl_debugging \
	absl_die_if_null \
	absl_dynamic_annotations \
	absl_flags \
	absl_flat_hash_map \
	absl_flat_hash_set \
	absl_function_ref \
	absl_hash \
	absl_layout \
	absl_log_initialize \
	absl_log_severity \
	absl_memory \
	absl_node_hash_map \
	absl_node_hash_set \
	absl_optional \
	absl_span \
	absl_status \
	absl_statusor \
	absl_strings \
	absl_synchronization \
	absl_time \
	absl_type_traits \
	absl_utility \
	absl_variant) || exit 1
echo "$libs" | sed "s|[^ ]*/libexecinfo\.so||g"
