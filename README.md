# hocon

`hocon` reads HOCON into Odin values and writes Odin values back as HOCON. The struct is the schema. Parsing converts HOCON to JSON, then decoding uses `core:encoding/json`.

## Usage

```odin
package main

import "core:fmt"
import hocon "hocon"

Mode :: enum {
	Fast,
	Safe,
}

Settings :: struct {
	port:         int             `doc:"Port to listen on."`,
	display_name: string          `json:"display-name" doc:"Name shown in the UI."`,
	mode:         Mode            `doc:"Runtime mode."`,
	tags:         [dynamic]string `doc:"Labels for the run."`,
}

main :: proc() {
	src := `
		# local config
		display-name = "demo"
		mode = Safe
		tags = [alpha, beta]
	`

	settings := Settings{
		port = 8080, // survives when the source does not set it
	}

	err := hocon.unmarshal(src, &settings, {file = "settings.conf"})
	if err != nil {
		fmt.eprintln(err)
		return
	}
	defer delete(settings.display_name)
	defer {
		for s in settings.tags {
			delete(s)
		}
		delete(settings.tags)
	}

	json_text, jerr := hocon.to_json(src)
	if jerr != nil {
		fmt.eprintln(jerr)
		return
	}
	defer delete(json_text)
	fmt.println(json_text)

	out, merr := hocon.marshal(settings)
	if merr != nil {
		fmt.eprintln(merr)
		return
	}
	defer delete(out)
	fmt.println(out)
}
```

## API

```odin
Problem :: struct { file: string, line, column: int, text: string } // text lives in context.temp_allocator
Error :: union { Problem }
Options :: struct { file: string, include: proc(data: rawptr, from, name: string) -> (text: string, found: bool), env: proc(data: rawptr, name: string) -> (value: string, found: bool), data: rawptr, unknown: enum { Refuse, Ignore }, max_size: int }
unmarshal :: proc(text: string, ptr: ^$T, options := Options{}, allocator := context.allocator) -> Error
unmarshal_any :: proc(text: string, ptr: any, options := Options{}, allocator := context.allocator) -> Error
to_json :: proc(text: string, options := Options{}, allocator := context.allocator) -> (data: string, err: Error)
marshal :: proc(v: any, allocator := context.allocator) -> (text: string, err: json.Marshal_Error)
```

Security defaults: `include == nil` refuses includes, `env == nil` disables env lookup, nesting limit 128, `max_size` defaults to 64 MB.

## In scope

HOCON object and array syntax, comments, substitutions in supported forms, and struct-driven decoding.

## Out of scope

`url()`, `classpath()`, `.properties`, `${X[]}`, numeric-key arrays, and unit durations or sizes.

## License

This package is MIT licensed (see `LICENSE`). The Lightbend reference fixtures in `tests/lightbend/` are Apache 2.0 licensed (see `tests/lightbend/LICENSE`).
