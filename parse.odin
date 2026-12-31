#+private
package hocon
import "core:encoding/json"
import "core:fmt"
import "core:log"
import "core:mem"
import "core:reflect"
import "core:strings"
import "core:unicode/utf8"
MAX_DEPTH        :: 128
DEFAULT_MAX_SIZE :: 64 * 1024 * 1024
Pos    :: struct { file, offset: i32 }
Null   :: struct {}
Number :: distinct string // exact source text
Space  :: distinct string // horizontal whitespace kept for string joins
Join   :: distinct []Node
Array  :: struct { items: [dynamic]Node, on_stack: bool }
Object :: struct { fields: [dynamic]Field, on_stack: bool }
Source :: struct { name, text: string, included: bool }
// values oldest-first; while resolving, self-ref sees only 0..<busy-1.
Field :: struct { key: string, key_at: Pos, values: [dynamic]Node, busy: int, resolved: ^Node, has_res: bool }
Ref_State :: enum u8 { Unresolved, Active, Done }
// previous: from +=, targets current field below busy-1; result nil when optional and missing.
Ref :: struct { path, prefix: []string, optional, previous: bool, state: Ref_State, result: ^Node }
Value :: union { Null, bool, Number, string, Space, ^Array, ^Object, Join, ^Ref }
Node  :: struct { at: Pos, value: Value }
Doc :: struct { arena: mem.Dynamic_Arena, alloc: mem.Allocator, sources: [dynamic]Source, options: Options,
	max_size: int, root: Node }
// prefix: include-site key path for substitutions; scope: key path of the object being parsed.
Parser :: struct { doc: ^Doc, src: int, text: string, pos: int, prefix, scope: []string }
make_problem :: proc(doc: ^Doc, at: Pos, format: string, args: ..any) -> Problem {
	file, line, column := doc.options.file, 1, 1
	if int(at.file) < len(doc.sources) {
		src := doc.sources[at.file]
		file = strings.clone(src.name, context.temp_allocator) if src.included else src.name
		for r in src.text[:min(int(at.offset), len(src.text))] {
			if r == '\n' { line, column = line + 1, 1 } else { column += 1 }
		}
	}
	text := fmt.tprintf(format, ..args)
	log.warnf("hocon: %q:%d:%d: %s", file, line, column, text)
	return Problem{file = file, line = line, column = column, text = text}
}
json_tag_info :: proc(tag: reflect.Struct_Tag) -> (name: string, omitempty: bool) {
	rest := reflect.struct_tag_get(tag, "json")
	name, _ = strings.split_iterator(&rest, ",")
	for part in strings.split_iterator(&rest, ",") { omitempty = omitempty || part == "omitempty" }
	return
}
add_field :: proc(doc: ^Doc, obj: ^Object, key: string, key_at: Pos, val: Node) {
	for &field in obj.fields {
		if field.key == key {
			field.key_at = key_at
			append(&field.values, val)
			return
		}
	}
	field := Field{key = key, key_at = key_at, values = make([dynamic]Node, doc.alloc)}
	append(&field.values, val)
	append(&obj.fields, field)
}
parse_doc :: proc(doc: ^Doc, text: string) -> Error {
	log.debugf("hocon: parsing %q (%d bytes)", doc.options.file, len(text))
	src_text := strings.clone(text, doc.alloc)
	doc.sources = make([dynamic]Source, doc.alloc)
	append(&doc.sources, Source{name = doc.options.file, text = src_text})
	p := Parser{doc = doc, text = src_text}
	validate_utf8(&p) or_return
	skip_blank(&p, true)
	if !has(&p, "[") {
		obj := new_object(doc)
		doc.root = Node{value = obj}
		return parse_body(&p, obj, 0)
	}
	arr := new_array(doc)
	doc.root = Node{value = arr}
	p.pos += 1
	parse_container(&p, nil, arr, 0, "]") or_return
	p.pos += 1
	skip_blank(&p, true)
	return nil if p.pos >= len(p.text) else fail(&p, "unexpected content after the root value")
}
parse_body :: proc(p: ^Parser, obj: ^Object, depth: int) -> Error {
	if !has(p, "{") { return parse_container(p, obj, nil, depth, "") }
	p.pos += 1
	parse_container(p, obj, nil, depth, "}") or_return
	p.pos += 1
	skip_blank(p, true)
	return nil if p.pos >= len(p.text) else fail(p, "unexpected content after the root value")
}
parse_container :: proc(p: ^Parser, obj: ^Object, arr: ^Array, depth: int, closer: string) -> Error {
	for {
		skip_blank(p, true)
		if p.pos >= len(p.text) { return nil if closer == "" else fail(p, "missing '%s'", closer) }
		if closer != "" && has(p, closer) { return nil }
		if has(p, ",") { return fail(p, "unexpected ','") }
		if arr != nil {
			append(&arr.items, parse_value(p, depth) or_return)
		} else if is_include(p) { parse_include(p, obj, depth) or_return } else { parse_field(p, obj, depth) or_return }
		skip_blank(p, false)
		if has(p, ",") {
			p.pos += 1
			skip_blank(p, true)
			if has(p, ",") { return fail(p, "two commas in a row") }
		} else if !(p.pos >= len(p.text) || has(p, "\n") || has(p, "}") || has(p, "]")) {
			return fail(p, "expected ',' or a new line after the value")
		}
	}
}
is_include :: proc(p: ^Parser) -> bool {
	if !has(p, "include") { return false }
	rest := p.text[p.pos+len("include"):]
	r, _ := utf8.decode_rune_in_string(rest)
	return len(rest) == 0 || is_space(r) || strings.has_prefix(rest, "#") || strings.has_prefix(rest, "//")
}
parse_include :: proc(p: ^Parser, obj: ^Object, depth: int) -> Error {
	doc := p.doc
	inc_at := here(p)
	p.pos += len("include")
	required := take(p, "required")
	if required && !take(p, "(") { return fail(p, "expected '('") }
	file := take(p, "file")
	if file && !take(p, "(") { return fail(p, "expected '('") }
	skip_blank(p, true)
	if has(p, "url(") || has(p, "classpath(") { return make_problem(doc, inc_at, "unsupported include") }
	if has(p, `"""`) { return make_problem(doc, inc_at, "include takes a JSON-quoted name") }
	name := parse_quoted(p) or_return
	if (file && !take(p, ")")) || (required && !take(p, ")")) { return fail(p, "expected ')'") }
	if doc.options.include == nil { return make_problem(doc, inc_at, "includes are disabled") }
	from := doc.sources[p.src].name
	text, found := doc.options.include(doc.options.data, from, name)
	if !found {
		if required { return make_problem(doc, inc_at, "required include %q not found", name) }
		log.warnf("hocon: optional include %q from %q was not found", name, from)
		return nil
	}
	if depth+1 > MAX_DEPTH { return fail(p, "includes nested deeper than %d", MAX_DEPTH) }
	log.debugf("hocon: parsing include %q from %q (%d bytes)", name, from, len(text))
	src_text := strings.clone(text, doc.alloc)
	append(&doc.sources, Source{name = strings.clone(name, doc.alloc), text = src_text, included = true})
	site := concat_path(p.scope, nil, doc.alloc)
	child := Parser{doc = doc, src = len(doc.sources) - 1, text = src_text, prefix = site, scope = site}
	validate_utf8(&child) or_return
	skip_blank(&child, true)
	if has(&child, "[") { return make_problem(doc, inc_at, "included root must be an object") }
	inc := new_object(doc)
	parse_body(&child, inc, depth+1) or_return
	for f in inc.fields { for v in f.values { add_field(doc, obj, f.key, f.key_at, v) } }
	return nil
}
take :: proc(p: ^Parser, tok: string) -> bool {
	skip_blank(p, true)
	if !has(p, tok) { return false }
	p.pos += len(tok)
	return true
}
parse_field :: proc(p: ^Parser, obj: ^Object, depth: int) -> Error {
	doc := p.doc
	key_at := here(p)
	path := parse_path(p) or_return
	skip_blank(p, false)
	sep_at := here(p)
	appends := take(p, "+=")
	if !appends && !take(p, ":") && !take(p, "=") && !has(p, "{") {
		return fail(p, "expected ':', '=', '+=' or '{' after the key")
	}
	skip_blank(p, true)
	value_depth := depth + len(path) - 1
	if value_depth > MAX_DEPTH { return fail(p, "nesting deeper than %d", MAX_DEPTH) }
	outer := p.scope
	p.scope = concat_path(outer, path, doc.alloc)
	defer p.scope = outer
	node := parse_value(p, value_depth) or_return
	// `a += v` becomes `a: ${a} [v]`: the self reference sees only the earlier assignments.
	if appends {
		prefix := concat_path(p.prefix, nil, doc.alloc)
		self := new_clone(Ref{path = path, prefix = prefix, optional = true, previous = true}, doc.alloc)
		items := new_array(doc)
		append(&items.items, node)
		join := make([]Node, 2, doc.alloc)
		join[0], join[1] = Node{at = sep_at, value = self}, Node{at = node.at, value = items}
		node = Node{at = sep_at, value = Join(join)}
	}
	for i := len(path) - 1; i > 0; i -= 1 {
		inner := new_object(doc)
		add_field(doc, inner, path[i], key_at, node)
		node = Node{at = key_at, value = inner}
	}
	add_field(doc, obj, path[0], key_at, node)
	return nil
}
parse_path :: proc(p: ^Parser) -> (path: []string, err: Error) {
	doc := p.doc
	segs := make([dynamic]string, doc.alloc)
	buf := strings.builder_make(doc.alloc)
	solid, parts := 0, 0 // solid: bytes of buf before its trailing blanks
	dot_at := here(p)
	for !(p.pos >= len(p.text) || has(p, "\n") || has(p, ",") || has(p, ":") || has(p, "=") || has(p, "{") ||
		has(p, "}") || has(p, "]") || has(p, "#") || has(p, "//") || has(p, "+=")) {
		rest := p.text[p.pos:]
		r, size := utf8.decode_rune_in_string(rest)
		switch {
		case has(p, "."):
			if parts == 0 { return nil, fail(p, "empty path element") }
			dot_at = here(p)
			append(&segs, strings.clone(string(buf.buf[:solid]), doc.alloc))
			strings.builder_reset(&buf)
			solid, parts = 0, 0
			p.pos += 1
		case has(p, `"`):
			strings.write_string(&buf, parse_quoted(p) or_return)
			solid, parts = len(buf.buf), parts+1
		case is_space(r):
			if parts > 0 { strings.write_string(&buf, rest[:size]) }
			p.pos += size
		case:
			n := unquoted_len(rest, true)
			if n == 0 { return nil, fail(p, "character not allowed in a key or path") }
			strings.write_string(&buf, rest[:n])
			solid, parts = len(buf.buf), parts+1
			p.pos += n
		}
	}
	if parts == 0 { return nil, make_problem(doc, dot_at, "expected a key") }
	append(&segs, strings.clone(string(buf.buf[:solid]), doc.alloc))
	return segs[:], nil
}
parse_value :: proc(p: ^Parser, depth: int) -> (node: Node, err: Error) {
	parts := make([dynamic]Node, p.doc.alloc)
	for {
		start := p.pos
		skip_blank(p, false)
		if p.pos >= len(p.text) || has(p, "\n") || has(p, ",") || has(p, "}") || has(p, "]") { break }
		if p.pos > start && len(parts) > 0 { append(&parts, Node{value = Space(p.text[start:p.pos])}) }
		append(&parts, parse_part(p, depth) or_return)
	}
	if len(parts) == 0 { return node, fail(p, "expected a value") }
	if len(parts) == 1 { return parts[0], nil }
	return Node{at = parts[0].at, value = Join(parts[:])}, nil
}
parse_part :: proc(p: ^Parser, depth: int) -> (node: Node, err: Error) {
	node.at = here(p)
	if (has(p, "{") || has(p, "[")) && depth+1 > MAX_DEPTH { return node, fail(p, "nesting deeper than %d", MAX_DEPTH) }
	switch {
	case has(p, "{"):
		obj := new_object(p.doc)
		p.pos += 1
		parse_container(p, obj, nil, depth+1, "}") or_return
		p.pos += 1
		node.value = obj
	case has(p, "["):
		arr := new_array(p.doc)
		p.pos += 1
		parse_container(p, nil, arr, depth+1, "]") or_return
		p.pos += 1
		node.value = arr
	case has(p, `"`): node.value = parse_quoted(p) or_return
	case has(p, "${"):
		p.pos += 2
		optional := has(p, "?")
		if optional { p.pos += 1 }
		path := parse_path(p) or_return
		if !has(p, "}") { return node, fail(p, "expected '}' to close the substitution") }
		p.pos += 1
		prefix := concat_path(p.prefix, nil, p.doc.alloc)
		node.value = new_clone(Ref{path = path, prefix = prefix, optional = optional}, p.doc.alloc)
	case: node.value = parse_unquoted(p) or_return
	}
	return node, nil
}
parse_unquoted :: proc(p: ^Parser) -> (v: Value, err: Error) {
	rest := p.text[p.pos:]
	n := 0
	switch {
	case strings.has_prefix(rest, "true"): v, n = true, 4
	case strings.has_prefix(rest, "false"): v, n = false, 5
	case strings.has_prefix(rest, "null"): v, n = Null{}, 4
	case '0' <= rest[0] && rest[0] <= '9' || (rest[0] == '-' && len(rest) > 1 && '0' <= rest[1] && rest[1] <= '9'):
		n = json_number_len(rest)
		v = Number(rest[:n])
	case:
		n = unquoted_len(rest, false)
		if n == 0 { return nil, fail(p, "character not allowed in an unquoted string") }
		v = string(rest[:n])
	}
	p.pos += n
	return v, nil
}
// Triple-quoted raw text, or JSON-quoted text. Errors point at the quote or the bad byte.
parse_quoted :: proc(p: ^Parser) -> (s: string, err: Error) {
	if has(p, `"""`) {
		rest := p.text[p.pos+3:]
		i := strings.index(rest, `"""`)
		if i < 0 { return "", make_problem(p.doc, here(p), "unterminated triple-quoted string") }
		j := i
		for j < len(rest) && rest[j] == '"' { j += 1 }
		p.pos += 3 + j
		return rest[:j-3], nil // a run of N closing quotes keeps N-3 of them
	}
	if !has(p, `"`) { return "", fail(p, "expected a quoted string") }
	t := json.make_tokenizer(p.text[p.pos:], .JSON, true)
	tok, jerr := json.get_token(&t)
	if jerr == nil && tok.kind == .String {
		if unq, uerr := json.unquote_string(tok, .JSON, p.doc.alloc); uerr == nil {
			p.pos += len(tok.text)
			return unq, nil
		}
	}
	bad := 0
	for i := 1; i < len(tok.text) && bad == 0; i += 1 {
		c := tok.text[i]
		if c < 0x20 { bad = i }
		if c == '\\' && (i + 1 >= len(tok.text) || !strings.contains_rune("\"\\bfnrtu/", rune(tok.text[i+1]))) { bad = i }
		if c == '\\' { i += 1 }
	}
	msg := "unterminated string"
	if bad > 0 { msg = "control character in a string" if tok.text[bad] < 0x20 else "invalid escape in a string" }
	return "", make_problem(p.doc, Pos{file = i32(p.src), offset = i32(p.pos + bad)}, msg)
}
unquoted_len :: proc(s: string, dots: bool) -> (n: int) {
	for n < len(s) {
		if strings.has_prefix(s[n:], "//") || (dots && s[n] == '.') { break }
		r, size := utf8.decode_rune_in_string(s[n:])
		if is_space(r) || is_forbidden(r) { break }
		n += size
	}
	return
}
json_number_len :: proc(s: string) -> int {
	i := 0
	if s[i] == '-' { i += 1 }
	if s[i] == '0' { i += 1 } else { for i < len(s) && '0' <= s[i] && s[i] <= '9' { i += 1 } }
	if i + 1 < len(s) && s[i] == '.' && '0' <= s[i+1] && s[i+1] <= '9' {
		i += 2
		for i < len(s) && '0' <= s[i] && s[i] <= '9' { i += 1 }
	}
	if i < len(s) && (s[i] == 'e' || s[i] == 'E') {
		j := i + 1
		if j < len(s) && (s[j] == '+' || s[j] == '-') { j += 1 }
		if j < len(s) && '0' <= s[j] && s[j] <= '9' {
			for i = j; i < len(s) && '0' <= s[i] && s[i] <= '9'; i += 1 {}
		}
	}
	return i
}
skip_blank :: proc(p: ^Parser, lines: bool) {
	for p.pos < len(p.text) {
		r, size := utf8.decode_rune_in_string(p.text[p.pos:])
		switch {
		case r == '\n' && lines: p.pos += 1
		case r == '\n': return
		case is_space(r): p.pos += size
		case has(p, "#") || has(p, "//"):
			for p.pos < len(p.text) && p.text[p.pos] != '\n' { p.pos += 1 }
		case: return
		}
	}
}
validate_utf8 :: proc(p: ^Parser) -> Error {
	for i := 0; i < len(p.text); {
		r, size := utf8.decode_rune_in_string(p.text[i:])
		if r == utf8.RUNE_ERROR && size == 1 {
			p.pos = i
			return fail(p, "invalid UTF-8")
		}
		i += size
	}
	return nil
}
is_space :: proc(r: rune) -> bool {
	switch r {
	case '\t'..='\r', 0x1C..=0x1F, ' ', 0xA0, 0x1680, 0x2000..=0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF:
		return true
	}
	return false
}
is_forbidden :: proc(r: rune) -> bool { return strings.contains_rune("$\"{}[]:=,+#`^?!@*&\\", r) }
has :: proc(p: ^Parser, s: string) -> bool { return strings.has_prefix(p.text[p.pos:], s) }
here :: proc(p: ^Parser) -> Pos { return Pos{file = i32(p.src), offset = i32(p.pos)} }
fail :: proc(p: ^Parser, format: string, args: ..any) -> Problem { return make_problem(p.doc, here(p), format, ..args) }
new_object :: proc(doc: ^Doc) -> ^Object {
	return new_clone(Object{fields = make([dynamic]Field, doc.alloc)}, doc.alloc)
}
new_array :: proc(doc: ^Doc) -> ^Array { return new_clone(Array{items = make([dynamic]Node, doc.alloc)}, doc.alloc) }
concat_path :: proc(a, b: []string, alloc: mem.Allocator) -> []string {
	out := make([]string, len(a) + len(b), alloc)
	copy(out, a)
	copy(out[len(a):], b)
	return out
}
