package hocon
import "base:runtime"
import "core:encoding/json"
import "core:log"
import "core:mem"
import "core:reflect"
import "core:strings"
Problem :: struct {
	file:         string,
	line, column: int,
	text:         string, // one sentence for the user, in context.temp_allocator
}
Error :: union { Problem }
Options :: struct {
	file:     string, // the name errors use
	include:  proc(data: rawptr, from, name: string) -> (text: string, found: bool), // nil refuses includes
	env:      proc(data: rawptr, name: string) -> (value: string, found: bool),      // nil leaves the environment out
	data:     rawptr,
	unknown:  enum { Refuse, Ignore }, // keys that the struct does not have
	max_size: int, // of the resolved document. 0 is 64 MB
}
// Fills ptr^. A field the text does not name keeps the value it has.
unmarshal :: proc(text: string, ptr: ^$T, options := Options{}, allocator := context.allocator) -> Error {
	return unmarshal_any(text, ptr, options, allocator)
}
unmarshal_any :: proc(text: string, ptr: any, options := Options{}, allocator := context.allocator) -> Error {
	v := reflect.any_base(ptr)
	bad_target := Problem{file = options.file, line = 1, column = 1, text = "target must be a non-nil pointer"}
	if v.data == nil || v.id == nil {
		log.warnf("hocon: %q: %s", options.file, bad_target.text)
		return bad_target
	}
	ti, is_ptr := type_info_of(v.id).variant.(^runtime.Type_Info_Pointer)
	if !is_ptr || ti.elem == nil || (^rawptr)(v.data)^ == nil {
		log.warnf("hocon: %q: %s", options.file, bad_target.text)
		return bad_target
	}
	doc: Doc
	mem.dynamic_arena_init(&doc.arena)
	defer mem.dynamic_arena_destroy(&doc.arena)
	root := prepare_doc(&doc, text, options) or_return
	fit_to_type(&root, ti.elem)
	b := strings.builder_make(doc.alloc)
	spans := make([dynamic]Span, doc.alloc)
	emit_json(&doc, root, &b, &spans) or_return
	flags: json.Unmarshal_Flags = {.Skip_Validation}
	if options.unknown == .Refuse { flags += {.Disallow_Unknown_Fields} }
	log.debugf("hocon: decoding %q into %v", options.file, ti.elem.id)
	jerr := json.unmarshal_any(transmute([]byte)strings.to_string(b), ptr, .JSON, allocator, flags)
	if jerr != nil { return map_json_error(&doc, jerr, spans[:], allocator) }
	log.infof("hocon: decoded %q into %v", options.file, ti.elem.id)
	return nil
}
to_json :: proc(text: string, options := Options{}, allocator := context.allocator) -> (data: string, err: Error) {
	doc: Doc
	mem.dynamic_arena_init(&doc.arena)
	defer mem.dynamic_arena_destroy(&doc.arena)
	root := prepare_doc(&doc, text, options) or_return
	b := strings.builder_make(allocator)
	defer if err != nil { strings.builder_destroy(&b) }
	emit_json(&doc, root, &b, nil) or_return
	log.infof("hocon: converted %q to JSON (%d bytes)", options.file, strings.builder_len(b))
	return strings.to_string(b), nil
}
@(private="file")
prepare_doc :: proc(doc: ^Doc, text: string, options: Options) -> (root: Node, err: Error) {
	doc.alloc, doc.options = mem.dynamic_arena_allocator(&doc.arena), options
	doc.max_size = options.max_size if options.max_size > 0 else DEFAULT_MAX_SIZE
	parse_doc(doc, text) or_return
	return resolve_doc(doc)
}
@(private="file")
Span :: struct { offset: int, at: Pos }
@(private="file")
fit_to_type :: proc(node: ^Node, ti: ^runtime.Type_Info) {
	base := runtime.type_info_base(ti)
	if u, is_union := base.variant.(^runtime.Type_Info_Union); is_union && len(u.variants) == 1 {
		base = runtime.type_info_base(u.variants[0])
	}
	#partial switch v in node.value {
	case Number:
		if _, ok := base.variant.(^runtime.Type_Info_String); ok { node.value = string(v) }
	case bool:
		if _, ok := base.variant.(^runtime.Type_Info_String); ok { node.value = string("true") if v else string("false") }
	case string:
		if _, ok := base.variant.(^runtime.Type_Info_Boolean); ok {
			switch v {
			case "true", "yes", "on": node.value = true
			case "false", "no", "off": node.value = false
			}
		}
	case ^Object:
		if _, ok := base.variant.(^runtime.Type_Info_Struct); ok {
			for &f in v.fields {
				if field_ti, found := find_struct_field(base.id, f.key); found && len(f.values) > 0 {
					fit_to_type(&f.values[0], field_ti)
				}
			}
		} else {
			val_ti: ^runtime.Type_Info
			#partial switch info in base.variant {
			case ^runtime.Type_Info_Map: val_ti = info.value
			case ^runtime.Type_Info_Enumerated_Array: val_ti = info.elem
			}
			if val_ti != nil {
				for &f in v.fields {
					if len(f.values) > 0 { fit_to_type(&f.values[0], val_ti) }
				}
			}
		}
	case ^Array:
		elem: ^runtime.Type_Info
		#partial switch info in base.variant {
		case ^runtime.Type_Info_Slice: elem = info.elem
		case ^runtime.Type_Info_Dynamic_Array: elem = info.elem
		case ^runtime.Type_Info_Fixed_Capacity_Dynamic_Array: elem = info.elem
		case ^runtime.Type_Info_Array: elem = info.elem
		case ^runtime.Type_Info_Enumerated_Array: elem = info.elem
		}
		if elem != nil {
			for &item in v.items { fit_to_type(&item, elem) }
		}
	}
}
@(private="file")
find_struct_field :: proc(id: typeid, key: string) -> (^runtime.Type_Info, bool) {
	fields := reflect.struct_fields_zipped(id)
	fallback: ^runtime.Type_Info
	for f in fields {
		name, _ := json_tag_info(f.tag)
		if name != "" && name == key && key != "-" { return f.type, true }
		if name == "" && fallback == nil && f.name == key && !(.Using in f.flags && key == "_") { fallback = f.type }
	}
	if fallback != nil { return fallback, true }
	for f in fields {
		if .Using in f.flags && f.name == "_" {
			_, is_struct := runtime.type_info_base(f.type).variant.(^runtime.Type_Info_Struct)
			if is_struct {
				if ti, found := find_struct_field(f.type.id, key); found { return ti, true }
			}
		}
	}
	return nil, false
}
@(private="file")
emit_json :: proc(doc: ^Doc, node: Node, b: ^strings.Builder, spans: ^[dynamic]Span) -> Error {
	if spans != nil { append(spans, Span{offset = strings.builder_len(b^), at = node.at}) }
	switch v in node.value {
	case Null: strings.write_string(b, "null")
	case bool: strings.write_string(b, "true" if v else "false")
	case Number: strings.write_string(b, string(v))
	case string: quote(doc, node.at, b, v) or_return
	case Space: quote(doc, node.at, b, string(v)) or_return
	case ^Array:
		strings.write_byte(b, '[')
		for item, i in v.items {
			if i > 0 { strings.write_byte(b, ',') }
			emit_json(doc, item, b, spans) or_return
		}
		strings.write_byte(b, ']')
	case ^Object:
		strings.write_byte(b, '{')
		for f, i in v.fields {
			if len(f.values) == 0 { return make_problem(doc, f.key_at, "empty field") }
			if i > 0 { strings.write_byte(b, ',') }
			if spans != nil { append(spans, Span{offset = strings.builder_len(b^), at = f.key_at}) }
			quote(doc, f.key_at, b, f.key) or_return
			strings.write_byte(b, ':')
			emit_json(doc, f.values[0], b, spans) or_return
		}
		strings.write_byte(b, '}')
	case Join, ^Ref: return make_problem(doc, node.at, "unresolved value")
	}
	if strings.builder_len(b^) > doc.max_size { return make_problem(doc, node.at, "resolved document exceeds max_size") }
	return nil
}
@(private="file")
quote :: proc(doc: ^Doc, at: Pos, b: ^strings.Builder, s: string) -> Error {
	err := json.write_quoted_json_string(strings.to_writer(b), s)
	if err != .None { return make_problem(doc, at, "cannot write JSON string") }
	return nil
}
@(private="file")
map_json_error :: proc(doc: ^Doc, err: json.Unmarshal_Error, spans: []Span, allocator: mem.Allocator) -> Error {
	switch e in err {
	case json.Unknown_Field_Error:
		defer delete(e.field, allocator)
		at := lookup_span(spans, e.token.offset)
		return make_problem(doc, at, "unknown key %q", e.field)
	case json.Unsupported_Type_Error:
		defer delete(e.field, allocator)
		at := lookup_span(spans, e.token.offset)
		if e.field != "" { return make_problem(doc, at, "key %q cannot be read as %v", e.field, e.id) }
		return make_problem(doc, at, "value cannot be read as %v", e.id)
	case json.Unmarshal_Data_Error: return make_problem(doc, {}, "cannot unmarshal value: %v", e)
	case json.Error: return make_problem(doc, {}, "json error: %v", e)
	}
	return nil
}
@(private="file")
lookup_span :: proc(spans: []Span, offset: int) -> Pos {
	lo, hi := 0, len(spans)
	for lo < hi {
		mid := (lo + hi) / 2
		if spans[mid].offset <= offset { lo = mid + 1 } else { hi = mid }
	}
	if lo == 0 { return {} }
	return spans[lo-1].at
}
