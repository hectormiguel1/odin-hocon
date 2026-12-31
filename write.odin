package hocon
import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:io"
import "core:log"
import "core:reflect"
import "core:slice"
import "core:strings"
// HOCON for `v`. A `doc:"..."` tag becomes a comment above its field.
marshal :: proc(v: any, allocator := context.allocator) -> (text: string, err: json.Marshal_Error) {
	log.debugf("hocon: marshaling %v", v.id)
	b := strings.builder_make(allocator)
	defer if err != nil {
		log.errorf("hocon: could not marshal %v: %v", v.id, err)
		strings.builder_destroy(&b)
	}
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
	w := strings.to_writer(&b)
	if v == nil { io.write_string(w, "null") or_return } else { write_block(w, v, 0) or_return }
	text = strings.to_string(b)
	log.infof("hocon: marshaled %v (%d bytes)", v.id, len(text))
	return
}
@(private="file")
write_block :: proc(w: io.Writer, v: any, depth: int) -> json.Marshal_Error {
	if depth > 0 { io.write_string(w, "{\n") or_return }
	#partial switch info in runtime.type_info_base(type_info_of(v.id)).variant {
	case ^runtime.Type_Info_Struct:
		if .raw_union in info.flags { return .Unsupported_Type }
		write_fields(w, v, info, depth) or_return
	case ^runtime.Type_Info_Map:
		write_entries(w, v, info, depth) or_return
	case:
		if depth != 0 { return .Unsupported_Type }
		return write_json(w, v)
	}
	if depth > 0 {
		for _ in 0..<((depth-1)*2) { io.write_byte(w, ' ') or_return }
		io.write_string(w, "}\n") or_return
	}
	return nil
}
@(private="file")
write_field :: proc(w: io.Writer, key: string, fv: any, depth: int) -> json.Marshal_Error {
	for _ in 0..<(depth*2) { io.write_byte(w, ' ') or_return }
	if key_is_bare(key) { io.write_string(w, key) or_return } else { json.write_quoted_json_string(w, key) or_return }
	if fv != nil {
		ti := runtime.type_info_base(type_info_of(fv.id))
		_, is_map := ti.variant.(^runtime.Type_Info_Map)
		sub, is_struct := ti.variant.(^runtime.Type_Info_Struct)
		if is_map || (is_struct && .raw_union not_in sub.flags) {
			io.write_string(w, " ") or_return
			return write_block(w, fv, depth+1)
		}
	}
	io.write_string(w, " = ") or_return
	write_json(w, fv) or_return
	io.write_byte(w, '\n') or_return
	return nil
}
@(private="file")
write_json :: proc(w: io.Writer, v: any) -> json.Marshal_Error {
	err := json.marshal_to_writer(w, v, {spec = .JSON, use_enum_names = true, sort_maps_by_key = true})
	if err == io.Error.Short_Write { return runtime.Allocator_Error.Out_Of_Memory }
	return err
}
@(private="file")
write_fields :: proc(w: io.Writer, v: any, info: ^runtime.Type_Info_Struct, depth: int) -> json.Marshal_Error {
	for name, i in info.names[:info.field_count] {
		json_name, omitempty := json_tag_info(reflect.Struct_Tag(info.tags[i]))
		if json_name == "-" || (json_name == "" && name == "_" && .Using not_in info.field_flags[i]) { continue }
		fv := any{rawptr(uintptr(v.data) + info.offsets[i]), info.types[i].id}
		if omitempty && is_empty_value(fv) { continue }
		if json_name == "" && name == "_" && .Using in info.field_flags[i] {
			base := runtime.type_info_base(info.types[i])
			if sub, ok := base.variant.(^runtime.Type_Info_Struct); ok && .raw_union not_in sub.flags {
				write_fields(w, fv, sub, depth) or_return
				continue
			}
		}
		if doc := reflect.struct_tag_get(reflect.Struct_Tag(info.tags[i]), "doc"); doc != "" {
			for line in strings.split_iterator(&doc, "\n") {
				for _ in 0..<(depth*2) { io.write_byte(w, ' ') or_return }
				io.write_string(w, "# ") or_return
				io.write_string(w, line) or_return
				io.write_byte(w, '\n') or_return
			}
		}
		write_field(w, json_name if json_name != "" else name, fv, depth) or_return
	}
	return nil
}
@(private="file")
write_entries :: proc(w: io.Writer, v: any, info: ^runtime.Type_Info_Map, depth: int) -> json.Marshal_Error {
	kti := runtime.type_info_base(info.key)
	_, is_int := kti.variant.(^runtime.Type_Info_Integer)
	key_str, is_str := kti.variant.(^runtime.Type_Info_String)
	if info.map_info == nil || (is_str && key_str.encoding != .UTF_8) || (!is_int && !is_str) { return .Unsupported_Type }
	Entry :: struct { key: string, value: any }
	sorted := make([dynamic]Entry, 0, runtime.map_cap((^runtime.Raw_Map)(v.data)^), context.temp_allocator) or_return
	it: int
	for key, val in reflect.iterate_map(v, &it) {
		append(&sorted, Entry{key = fmt.tprint(any{key.data, kti.id}), value = val})
	}
	slice.sort_by(sorted[:], proc(i, j: Entry) -> bool { return i.key < j.key })
	for entry in sorted { write_field(w, entry.key, entry.value, depth) or_return }
	return nil
}
@(private="file")
key_is_bare :: proc(key: string) -> bool {
	if key == "" || key == "include" || strings.contains(key, "//") { return false }
	for r in key { if r < 0x20 || r == '.' || is_space(r) || is_forbidden(r) { return false } }
	return true
}
// `omitempty` per `core:encoding/json`; the core type keeps an enum's backing integer from counting as empty
@(private="file")
is_empty_value :: proc(v: any) -> bool {
	if v == nil { return true }
	ti := runtime.type_info_core(type_info_of(v.id))
	bv := any{v.data, ti.id}
	#partial switch _ in ti.variant {
	case ^runtime.Type_Info_String, ^runtime.Type_Info_Slice, ^runtime.Type_Info_Dynamic_Array,
	     ^runtime.Type_Info_Fixed_Capacity_Dynamic_Array, ^runtime.Type_Info_Map:
		return reflect.length(bv) == 0
	case ^runtime.Type_Info_Any, ^runtime.Type_Info_Type_Id, ^runtime.Type_Info_Pointer,
	     ^runtime.Type_Info_Multi_Pointer, ^runtime.Type_Info_Procedure, ^runtime.Type_Info_Union,
	     ^runtime.Type_Info_Bit_Set, ^runtime.Type_Info_Soa_Pointer:
		return reflect.is_nil(bv)
	}
	return false
}
