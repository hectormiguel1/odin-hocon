#+test
package hocon

import "core:encoding/json"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"

@(private = "file")
tracked :: proc(t: ^testing.T, body: proc(t: ^testing.T)) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	prev := context.allocator
	context.allocator = mem.tracking_allocator(&track)
	body(t)
	context.allocator = prev
	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
	mem.tracking_allocator_destroy(&track)
}

@(private = "file")
json_equal :: proc(a, b: json.Value) -> bool {
	switch av in a {
	case json.Null:
		_, ok := b.(json.Null)
		return ok
	case json.Boolean:
		bv, ok := b.(json.Boolean)
		return ok && av == bv
	case json.String:
		bv, ok := b.(json.String)
		return ok && av == bv
	case json.Integer:
		#partial switch bv in b {
		case json.Integer: return av == bv
		case json.Float: return f64(av) == bv
		}
	case json.Float:
		#partial switch bv in b {
		case json.Integer: return av == f64(bv)
		case json.Float: return av == bv
		}
	case json.Array:
		bv, ok := b.(json.Array)
		if !ok || len(av) != len(bv) { return false }
		for i in 0 ..< len(av) {
			if !json_equal(av[i], bv[i]) { return false }
		}
		return true
	case json.Object:
		bv, ok := b.(json.Object)
		if !ok || len(av) != len(bv) { return false }
		for k, v in av {
			ov, ok2 := bv[k]
			if !ok2 || !json_equal(v, ov) { return false }
		}
		return true
	}
	return false
}

@(private = "file")
mock_inc :: proc(data: rawptr, from, name: string) -> (string, bool) {
	_ = data
	_ = from
	switch name {
	case "sub.conf": return "x = 2\ny = 3\n", true
	case "rel.conf": return "x = 2\nz = ${x}\nr = ${root_v}\n", true
	case "nested.conf": return "port = \"nope\"\n", true
	case "arr.conf": return "[1, 2]\n", true
	case "loop.conf": return "include \"loop.conf\"\n", true
	}
	return "", false
}

@(private = "file")
mock_env :: proc(data: rawptr, name: string) -> (string, bool) {
	_ = data
	switch name {
	case "PORT": return "8080", true
	case "EMPTY": return "", true
	}
	return "", false
}

@(private = "file")
expect_problem :: proc(t: ^testing.T, name: string, err: Error, file := "", line := 0, col := 0, substr := "") {
	p, ok := err.(Problem)
	if !testing.expectf(t, ok, "%s: expected Problem, got %v", name, err) { return }
	testing.expectf(t, len(p.text) > 0, "%s: empty Problem.text", name)
	testing.expectf(t, file == "" || p.file == file, "%s: file %q != %q", name, p.file, file)
	testing.expectf(t, line == 0 || p.line == line, "%s: line %d != %d", name, p.line, line)
	testing.expectf(t, col == 0 || p.column == col, "%s: col %d != %d", name, p.column, col)
	testing.expectf(t, substr == "" || strings.contains(p.text, substr), "%s: %q lacks %q", name, p.text, substr)
}

@(private = "file")
expect_json_err :: proc(t: ^testing.T, name, text: string, opts := Options{}, line := 0, col := 0) {
	got, err := to_json(text, opts)
	if err == nil { delete(got) }
	expect_problem(t, name, err, "", line, col)
}

@(private = "file")
expect_json_val :: proc(t: ^testing.T, name, hocon_text: string, want_val: json.Value, opts := Options{}) {
	got_text, err := to_json(hocon_text, opts)
	defer delete(got_text)
	if !testing.expectf(t, err == nil, "%s: unexpected error %v", name, err) { return }
	got_val, gerr := json.parse_string(got_text, .JSON, true)
	defer json.destroy_value(got_val)
	testing.expectf(t, gerr == nil, "%s: json parse err %v (%s)", name, gerr, got_text)
	if gerr == nil {
		testing.expectf(t, json_equal(got_val, want_val), "%s: got %s", name, got_text)
	}
}

@(private = "file")
expect_json :: proc(t: ^testing.T, name, hocon_text, want_text: string, opts := Options{}) {
	want_val, werr := json.parse_string(want_text, .JSON, true)
	defer json.destroy_value(want_val)
	if testing.expectf(t, werr == nil, "%s: invalid want JSON %v", name, werr) {
		expect_json_val(t, name, hocon_text, want_val, opts)
	}
}

@(test)
test_lightbend_equiv :: proc(t: ^testing.T) {
	tracked(t, proc(t: ^testing.T) {
		dirs := [?]string{
			#directory + "/tests/lightbend/equiv01", #directory + "/tests/lightbend/equiv02",
			#directory + "/tests/lightbend/equiv04", #directory + "/tests/lightbend/equiv05",
		}
		tested := 0
		for dir in dirs {
			orig_path, _ := os.join_path({dir, "original.json"}, context.allocator)
			defer delete(orig_path)
			orig_raw, oerr := os.read_entire_file_from_path(orig_path, context.allocator)
			defer delete(orig_raw)
			if !testing.expectf(t, oerr == nil, "%s: read error %v", orig_path, oerr) { continue }
			orig_val, jerr := json.parse_bytes(orig_raw, .JSON, true)
			defer json.destroy_value(orig_val)
			entries, derr := os.read_all_directory_by_path(dir, context.allocator)
			defer os.file_info_slice_delete(entries, context.allocator)
			if !testing.expectf(t, jerr == nil && derr == nil, "%s: setup %v / %v", dir, jerr, derr) { continue }
			for entry in entries {
				is_cfg := strings.has_suffix(entry.name, ".conf") || strings.has_suffix(entry.name, ".json")
				if entry.type == .Directory || entry.name == "original.json" || !is_cfg { continue }
				raw, rerr := os.read_entire_file_from_path(entry.fullpath, context.allocator)
				defer delete(raw)
				if !testing.expectf(t, rerr == nil, "%s: read error %v", entry.fullpath, rerr) { continue }
				expect_json_val(t, entry.fullpath, string(raw), orig_val)
				tested += 1
			}
		}
		testing.expect(t, tested > 0)
	})
}

@(test)
test_spec_table :: proc(t: ^testing.T) {
	tracked(t, proc(t: ^testing.T) {
		Case :: struct { name, hocon, want: string, opts: Options }
		none := Options{}
		inc := Options{include = mock_inc}
		env := Options{env = mock_env}
		tq := "a = \"\"\"\"hello\"\"\"\nb = \"\"\"hello\"\"\"\"\nc = \"\"\"\"\"\"\"\""
		pk := "a.b.c = 1\n10.0foo = 1\n3.14 = 1\na.\"\".b = 1\na b c = 1\ntrue = 1"
		om := "a = ${?missing}\nb = ${?missing}foo\nc = [1, ${?missing}, 2]\nd = 1\nd = ${?missing}"
		cases := [?]Case{
			{"json", `{"a":1,"b":[true,null,2.5],"c":"x"}`, `{"a":1,"b":[true,null,2.5],"c":"x"}`, none},
			{"comments", "# c1\n// c2\na = 1\nb = 2", `{"a":1,"b":2}`, none},
			{"empty", "", `{}`, none},
			{"seps", "a=1\nb:2\nc { d = 3 }", `{"a":1,"b":2,"c":{"d":3}}`, none},
			{"nl_comma", "a = [1\n2,]\nb = {x:1\ny:2,}", `{"a":[1,2],"b":{"x":1,"y":2}}`, none},
			{"ws_bom", "\ufeffa\u00a0=\u00a01", `{"a":1}`, none},
			{"unquoted", "a =   hello   world   ", `{"a":"hello   world"}`, none},
			{"triple_q", tq, `{"a":"\"hello","b":"hello\"","c":"\"\""}`, none},
			{"escapes", `a = "\n\t\\\/\b\f\r\"\uD83D\uDE00"`, `{"a":"\n\t\\/\b\f\r\"😀"}`, none},
			{"num_join", "a = 1e5 foo", `{"a":"1e5 foo"}`, none},
			{"arr_join", "a = [1, 2] [3, 4]", `{"a":[1,2,3,4]}`, none},
			{"obj_join", "a = {x:1} {y:2}", `{"a":{"x":1,"y":2}}`, none},
			{"path_keys", pk, `{"a":{"b":{"c":1},"":{"b":1}},"10":{"0foo":1},"3":{"14":1},"a b c":1,"true":1}`, none},
			{"null_clr", "{a:{x:1}, a:null, a:{y:2}}", `{"a":{"y":2}}`, none},
			{"fwd_ref", "a = ${b}\nb = 1", `{"a":1,"b":1}`, none},
			{"opt_miss", om, `{"b":"foo","c":[1,2],"d":1}`, none},
			{"self_opt", "a = ${?a}foo", `{"a":"foo"}`, none},
			{"self_mrg", "foo:{a:{c:1}}\nfoo:${foo.a}\nfoo:{a:2}", `{"foo":{"a":2,"c":1}}`, none},
			{"self_sib", "bar:{foo:42,baz:${bar.foo}}\nbar:{foo:43}", `{"bar":{"foo":43,"baz":43}}`, none},
			{"dead_ovr", "foo = ${nope}\nfoo = 42", `{"foo":42}`, none},
			{"plus_eq", "f += 1\nx = [1]\nx += 2\na.b += 2", `{"f":[1],"x":[1,2],"a":{"b":[2]}}`, none},
			{"inc_plain", `include "sub.conf"`, `{"x":2,"y":3}`, inc},
			{"inc_file", `include file("sub.conf")`, `{"x":2,"y":3}`, inc},
			{"inc_miss", "include \"missing.conf\"\nx = 1", `{"x":1}`, inc},
			{"inc_req", `include required("sub.conf")`, `{"x":2,"y":3}`, inc},
			{"inc_nest", "root_v = 9\na { include \"rel.conf\" }", `{"root_v":9,"a":{"x":2,"z":2,"r":9}}`, inc},
			{"inc_ovr", "x = 1\ninclude \"sub.conf\"\ny = 9", `{"x":2,"y":9}`, inc},
			{"env_ok", "p = ${PORT}\ne = ${EMPTY}", `{"p":"8080","e":""}`, env},
			{"env_blk", "PORT = null\np = ${PORT}", `{"PORT":null,"p":null}`, env},
			{"env_nil", "p = ${?PORT}", `{}`, none},
		}
		for c in cases {
			expect_json(t, c.name, c.hocon, c.want, c.opts)
		}
	})
}

@(test)
test_bad_input_table :: proc(t: ^testing.T) {
	tracked(t, proc(t: ^testing.T) {
		Bad :: struct { name, text: string, line, col: int, use_inc: bool }
		cases := [?]Bad{
			{"stray_brace", "}", 1, 1, false},
			{"double_comma", "[1,,2]", 1, 4, false},
			{"leading_comma", "[,1]", 1, 2, false},
			{"unclosed_str", `"hi`, 1, 1, false},
			{"unclosed_nl", "a = \"hi\nb = 1", 1, 5, false},
			{"raw_ctrl", "\"x\x01y\"", 1, 3, false},
			{"bad_escape", `"\q"`, 1, 2, false},
			{"unclosed_triple", `"""hi`, 1, 1, false},
			{"lead_dot", ".a = 1", 1, 1, false},
			{"double_dot", "a..b = 1", 1, 3, false},
			{"trail_dot", "a. = 1", 1, 2, false},
			{"forbidden_at", "a = @", 1, 5, false},
			{"unresolved", "a = ${missing}", 1, 5, false},
			{"direct_cycle", "a = ${a}", 1, 5, false},
			{"mutual_cycle", "a = ${b}\nb = ${a}", 2, 5, false},
			{"obj_cycle", "a = { b = ${a} }", 1, 11, false},
			{"arr_cycle", "a = [${a}]", 1, 6, false},
			{"mixed_join", "a = {x:1} [2]", 1, 11, false},
			{"quoted_space_obj", `a = {x:1} " " {y:2}`, 1, 11, false},
			{"plus_eq_non_arr", "a = 1\na += 2", 2, 3, false},
			{"inc_nil", `include "sub.conf"`, 1, 1, false},
			{"inc_req_missing", `include required("missing.conf")`, 1, 1, true},
			{"inc_url", `include url("http://x")`, 1, 1, true},
			{"inc_classpath", `include classpath("x")`, 1, 1, true},
			{"inc_array_root", `include "arr.conf"`, 1, 1, true},
		}
		for c in cases {
			opts := Options{include = mock_inc} if c.use_inc else Options{}
			expect_json_err(t, c.name, c.text, opts, c.line, c.col)
		}
	})
}

@(test)
test_unmarshal_behavior :: proc(t: ^testing.T) {
	tracked(t, proc(t: ^testing.T) {
		Cfg :: struct {
			host, version, flag:                  string,
			port:                                 int,
			yes_b, no_b, on_b, off_b, ts_b, fs_b: bool,
		}
		Small :: struct { port: int }
		cfg := Cfg{host = "localhost", port = 9}
		src := "port = \"80\"\nversion = 1.10\nflag = true\nyes_b = yes\n" +
			"no_b = no\non_b = on\noff_b = off\nts_b = \"true\"\nfs_b = \"false\"\n"
		err := unmarshal(src, &cfg)
		defer delete(cfg.version)
		defer delete(cfg.flag)
		testing.expectf(t, err == nil, "fit error: %v", err)
		testing.expect(t, cfg.host == "localhost" && cfg.port == 80)
		testing.expect(t, cfg.version == "1.10" && cfg.flag == "true")
		testing.expect(t, cfg.yes_b && !cfg.no_b && cfg.on_b && !cfg.off_b && cfg.ts_b && !cfg.fs_b)

		small: Small
		main_opt := Options{file = "settings.conf"}
		ign_opt := Options{file = "settings.conf", unknown = .Ignore}
		inc_opt := Options{file = "settings.conf", include = mock_inc}
		expect_problem(t, "unknown_refuse", unmarshal("extra = 1\n", &small, main_opt), "settings.conf", 1, 1)
		err = unmarshal("extra = 1\nport = 9\n", &small, ign_opt)
		testing.expect(t, err == nil && small.port == 9)
		expect_problem(t, "wrong_main", unmarshal("port = \"bad\"\n", &small, main_opt), "settings.conf", 1, 8, "port")
		expect_problem(t, "wrong_inc", unmarshal(`include "nested.conf"`, &small, inc_opt), "nested.conf", 1, 8, "port")
		val := 0
		expect_problem(t, "non_ptr", unmarshal_any("a = 1", val))
	})
}

@(test)
test_marshal_roundtrip :: proc(t: ^testing.T) {
	tracked(t, proc(t: ^testing.T) {
		Theme :: enum { Dark, Light }
		Base :: struct { id: int }
		Nested :: struct { label: string }
		Full :: struct {
			using _: Base,
			port:       int `doc:"Where the server listens"`,
			ratio:      f64,
			enabled:    bool,
			title:      string `json:"display-name"`,
			secret:     string `json:"-"`,
			empty_opt:  string `json:",omitempty"`,
			theme:      Theme,
			nested:     Nested,
			tags:       []string,
			nums:       [dynamic]int,
			pair:       [2]int,
			scores:     map[string]int,
			palette:    [Theme]int,
			limit:      Maybe(int),
		}
		free_full :: proc(f: ^Full) {
			delete(f.title)
			delete(f.empty_opt)
			delete(f.nested.label)
			for s in f.tags { delete(s) }
			delete(f.tags)
			delete(f.nums)
			for k in f.scores { delete(k) }
			delete(f.scores)
		}
		v := Full{
			id = 42, port = 8080, ratio = 2.5, enabled = true,
			title = "hello", secret = "hidden", theme = .Light,
			nested = Nested{label = "inner"}, tags = {"alpha", "beta"},
			pair = {3, 4}, palette = {.Dark = 1, .Light = 2}, limit = 7,
		}
		append(&v.nums, 10, 20)
		defer delete(v.nums)
		v.scores["ok"] = 1
		v.scores["a.b"] = 2
		defer delete(v.scores)

		text, merr := marshal(v)
		defer delete(text)
		if !testing.expectf(t, merr == nil, "marshal error: %v", merr) { return }
		testing.expect(t, strings.contains(text, "# Where the server listens"))
		testing.expect(t, strings.contains(text, "display-name"))
		testing.expect(t, !strings.contains(text, "hidden") && !strings.contains(text, "empty_opt"))
		js, jerr := to_json(text)
		defer delete(js)
		testing.expectf(t, jerr == nil, "to_json error: %v", jerr)

		got: Full
		uerr := unmarshal(text, &got)
		defer free_full(&got)
		if !testing.expectf(t, uerr == nil, "unmarshal error: %v", uerr) { return }
		testing.expect(t, got.id == v.id && got.port == v.port && got.ratio == v.ratio && got.enabled == v.enabled)
		testing.expect(t, got.title == v.title && got.secret == "" && got.empty_opt == "" && got.theme == v.theme)
		testing.expect(t, got.nested.label == v.nested.label && got.pair == v.pair)
		testing.expect(t, got.palette == v.palette && got.limit == v.limit)
		testing.expect(t, slice.equal(got.tags, v.tags) && slice.equal(got.nums[:], v.nums[:]))
		if testing.expect_value(t, len(got.scores), len(v.scores)) {
			for k, val in v.scores {
				testing.expect_value(t, got.scores[k], val)
			}
		}
	})
}

@(test)
test_limits :: proc(t: ^testing.T) {
	tracked(t, proc(t: ^testing.T) {
		b := strings.builder_make()
		defer strings.builder_destroy(&b)
		Limit :: struct { name, pre, rep, mid, suf: string, n: int, opts: Options }
		cases := [?]Limit{
			{"arr_depth", "a = ", "[", "", "]", 129, {}},
			{"obj_depth", "", "{a:", "1", "}", 129, {}},
			{"inc_loop", `include "loop.conf"`, "", "", "", 0, {include = mock_inc}},
			{"exp_double", "a = \"xxxxxxxxxx\"\n", "a = ${a}${a}\n", "", "", 30, {max_size = 64 * 1024}},
		}
		for c in cases {
			strings.builder_reset(&b)
			strings.write_string(&b, c.pre)
			for _ in 0 ..< c.n { strings.write_string(&b, c.rep) }
			strings.write_string(&b, c.mid)
			for _ in 0 ..< c.n { strings.write_string(&b, c.suf) }
			expect_json_err(t, c.name, strings.to_string(b), c.opts)
		}
	})
}
