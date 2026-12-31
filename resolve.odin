#+private
package hocon
import "core:log"
import "core:strings"
Resolver :: struct { doc: ^Doc, root: ^Object, cur_field: ^Field }
make_node :: proc(doc: ^Doc, at: Pos, value: Value) -> ^Node {
	return new_clone(Node{at = at, value = value}, doc.alloc)
}
resolve_doc :: proc(doc: ^Doc) -> (root: Node, err: Error) {
	log.debugf("hocon: resolving %q across %d source(s)", doc.options.file, len(doc.sources))
	r := Resolver{doc = doc}
	if obj, ok := doc.root.value.(^Object); ok { r.root = obj }
	return materialize(&r, doc.root, 0)
}
value_of :: proc(r: ^Resolver, f: ^Field, below: int) -> (node: ^Node, ok: bool, err: Error) {
	if below == len(f.values) && f.has_res { return f.resolved, f.resolved != nil, nil }
	prev_busy, prev_field := f.busy, r.cur_field
	defer f.busy = prev_busy
	defer r.cur_field = prev_field
	r.cur_field = f
	for i := below - 1; i >= 0; i -= 1 {
		f.busy = i + 1
		v, found := eval_node(r, f.values[i]) or_return
		if !found { continue }
		if node == nil {
			node = v
			if _, is_obj := v.value.(^Object); !is_obj { break }
		} else if older, is_obj := v.value.(^Object); is_obj {
			node = make_node(r.doc, node.at, merge_objects(r.doc, older, node.value.(^Object)))
		} else { break }
	}
	ok = node != nil
	if below == len(f.values) { f.resolved, f.has_res = node, true }
	return
}
merge_objects :: proc(doc: ^Doc, older, newer: ^Object) -> ^Object {
	out := new_object(doc)
	for src in ([2]^Object{older, newer}) {
		for f in src.fields { for v in f.values { add_field(doc, out, f.key, f.key_at, v) } }
	}
	return out
}
eval_node :: proc(r: ^Resolver, node: Node) -> (res: ^Node, ok: bool, err: Error) {
	#partial switch v in node.value {
	case ^Ref: return eval_ref(r, node.at, v)
	case Join: return eval_join(r, node.at, v)
	case: return make_node(r.doc, node.at, node.value), true, nil
	}
}
eval_ref :: proc(r: ^Resolver, at: Pos, ref: ^Ref) -> (res: ^Node, ok: bool, err: Error) {
	if ref.state == .Done { return ref.result, ref.result != nil, nil }
	if ref.state == .Active && ref.optional { return nil, false, nil }
	if ref.state == .Active { return nil, false, make_problem(r.doc, at, "circular reference") }
	ref.state = .Active
	defer if err != nil { ref.state = .Unresolved }
	if ref.previous {
		if r.cur_field != nil && r.cur_field.busy > 1 { res, ok = value_of(r, r.cur_field, r.cur_field.busy - 1) or_return }
	} else if r.root != nil {
		if len(ref.prefix) > 0 { res, ok = lookup_path(r, r.root, ref.prefix, ref.path) or_return }
		if !ok { res, ok = lookup_path(r, r.root, nil, ref.path) or_return }
	}
	if !ok && !ref.previous && r.doc.options.env != nil {
		name := strings.join(ref.path, ".", context.temp_allocator)
		if value, found := r.doc.options.env(r.doc.options.data, name); found {
			log.debug("hocon: resolved substitution from the environment")
			res, ok = make_node(r.doc, at, value), true
		}
	}
	if ok {
		if obj, is_obj := res.value.(^Object); is_obj && obj.on_stack { ok = false }
		if arr, is_arr := res.value.(^Array); is_arr && arr.on_stack { ok = false }
		if !ok && !ref.optional { return nil, false, make_problem(r.doc, at, "circular reference") }
	}
	ref.state, ref.result = .Done, res if ok else nil
	if ok { return res, true, nil }
	if ref.optional { return nil, false, nil }
	name := strings.join(ref.path, ".", context.temp_allocator)
	return nil, false, make_problem(r.doc, at, "unresolved reference %q", name)
}
lookup_path :: proc(r: ^Resolver, start: ^Object, prefix, path: []string) -> (res: ^Node, ok: bool, err: Error) {
	cur := start
	for parts, group in ([2][]string{prefix, path}) {
		for seg, i in parts {
			found := false
			for &f in cur.fields {
				if f.key != seg { continue }
				res, found = value_of(r, &f, f.busy - 1 if f.busy > 0 else len(f.values)) or_return
				break
			}
			if !found { return nil, false, nil }
			if i < len(parts) - 1 || (group == 0 && len(path) > 0) {
				if next, is_obj := res.value.(^Object); is_obj { cur = next } else { return nil, false, nil }
			}
		}
	}
	return res, len(prefix)+len(path) > 0, nil
}
eval_join :: proc(r: ^Resolver, at: Pos, parts: Join) -> (res: ^Node, ok: bool, err: Error) {
	values := make([dynamic]^Node, r.doc.alloc)
	for part in parts {
		v, found := eval_node(r, part) or_return
		if found { append(&values, v) }
	}
	first, last := len(values), 0
	for i in 0 ..< len(values) {
		if _, sp := values[i].value.(Space); !sp { first, last = min(first, i), i + 1 }
	}
	if first == last { return nil, false, nil }
	if last-first == 1 { return values[first], true, nil }
	#partial switch head in values[first].value {
	case ^Object:
		merged := head
		for i in first+1 ..< last {
			if _, sp := values[i].value.(Space); sp { continue }
			next, is_obj := values[i].value.(^Object)
			if !is_obj { return nil, false, make_problem(r.doc, values[i].at, "cannot concatenate incompatible values") }
			merged = merge_objects(r.doc, merged, next)
		}
		return make_node(r.doc, at, merged), true, nil
	case ^Array:
		joined := new_array(r.doc)
		for i in first ..< last {
			if _, sp := values[i].value.(Space); sp { continue }
			next, is_arr := values[i].value.(^Array)
			if !is_arr { return nil, false, make_problem(r.doc, values[i].at, "cannot concatenate incompatible values") }
			if len(joined.items)+len(next.items) > r.doc.max_size {
				return nil, false, make_problem(r.doc, at, "resolved document exceeds max_size")
			}
			append(&joined.items, ..next.items[:])
		}
		return make_node(r.doc, at, joined), true, nil
	}
	b := strings.builder_make(r.doc.alloc)
	for i in first ..< last {
		piece: string
		#partial switch v in values[i].value {
		case Null: piece = "null"
		case bool: piece = "true" if v else "false"
		case Number: piece = string(v)
		case string: piece = v
		case Space: piece = string(v)
		case: return nil, false, make_problem(r.doc, at, "cannot concatenate incompatible values")
		}
		if strings.builder_len(b)+len(piece) > r.doc.max_size {
			return nil, false, make_problem(r.doc, at, "resolved document exceeds max_size")
		}
		strings.write_string(&b, piece)
	}
	return make_node(r.doc, at, strings.to_string(b)), true, nil
}
materialize :: proc(r: ^Resolver, node: Node, depth: int) -> (out: Node, err: Error) {
	if depth > MAX_DEPTH { return {}, make_problem(r.doc, node.at, "nesting exceeds %d", MAX_DEPTH) }
	#partial switch v in node.value {
	case ^Object:
		if v.on_stack { return {}, make_problem(r.doc, node.at, "circular reference") }
		v.on_stack = true
		defer v.on_stack = false
		obj := new_object(r.doc)
		for &f in v.fields {
			val, found := value_of(r, &f, len(f.values)) or_return
			if !found { continue }
			mat := materialize(r, val^, depth+1) or_return
			add_field(r.doc, obj, f.key, f.key_at, mat)
		}
		return Node{at = node.at, value = obj}, nil
	case ^Array:
		if v.on_stack { return {}, make_problem(r.doc, node.at, "circular reference") }
		v.on_stack = true
		defer v.on_stack = false
		arr := new_array(r.doc)
		for item in v.items {
			val, found := eval_node(r, item) or_return
			if !found { continue }
			mat := materialize(r, val^, depth+1) or_return
			append(&arr.items, mat)
		}
		return Node{at = node.at, value = arr}, nil
	case: return node, nil
	}
}
