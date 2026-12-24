# API Reference

This document provides an overview of the yaml library API. For full documentation, generate the autodocs using `zig build docs`.

## Quick Reference

### Main Module: `yaml`

```zig
const yaml = @import("yaml");
```

## Loading Documents

### Primary Functions

| Function | Description |
|----------|-------------|
| `loadAll(allocator, input, options)` | Parse all YAML documents from a string |
| `loadAllWithDetails(allocator, input, options)` | Parse with detailed error information |
| `loadAllFromFile(allocator, io, path, options)` | Parse all documents from a file |
| `loadAllFromReader(allocator, reader, options)` | Parse from a `*std.Io.Reader` |

The last two, and `streamEventsFromReader`, read all of the input into memory.
They return `error.InputTooLarge` for more than `max_bytes` bytes, and never take
a part of the input for all of it: when reading fails half-way, a reader gives
`error.ReadFailed` and a file the error of the file system. For a file of your
own, pass `file.readerStreaming(io, &buffer)`: `file.reader()` ends at the size
that the file system gives, which is 0 for files in `/proc`.

### Usage

```zig
// Basic parsing
const docs = try yaml.loadAll(allocator, input, .{});
defer {
    for (docs) |*d| d.deinit();
    allocator.free(docs);
}

// With detailed errors
var result = yaml.loadAllWithDetails(allocator, input, .{});
if (result.parse_error) |err| {
    std.debug.print("Error: {s} at {d}:{d}\n", .{
        err.message(), err.line, err.col,
    });
} else {
    defer result.deinit(allocator);
    // Use result.documents...
}
```

## Streaming Parser

For memory-efficient processing of large documents.

### Parser

```zig
var parser = try yaml.Parser.init(allocator, input, .{});
defer parser.deinit();

while (true) {
    const event = try parser.nextEvent();
    if (event == .stream_end) break;

    switch (event) {
        .scalar => |s| processScalar(s.value),
        .map_start => startObject(),
        .map_end => endObject(),
        else => {}, // ...
    }
}
```

### EventIterator

```zig
var iter = try yaml.streamEvents(allocator, input, .{});
defer iter.deinit();

while (try iter.next()) |event| {
    std.debug.print("{s}\n", .{@tagName(event)});
}
```

`streamEventsFromReader(allocator, reader, options)` gives an `OwnedEventIterator`,
which also owns the text: use its field `iterator`, and `deinit(allocator)`.

### Events

| Event | Description |
|-------|-------------|
| `stream_start` | Beginning of the YAML stream |
| `stream_end` | End of the YAML stream |
| `doc_start` | Document boundary (---) |
| `doc_end` | Document end (...) |
| `scalar` | Scalar value with tag, anchor, style |
| `seq_start` | Start of sequence |
| `seq_end` | End of sequence |
| `map_start` | Start of mapping |
| `map_end` | End of mapping |
| `alias` | Alias reference (*name) |

## Document Graph

The Document type preserves YAML structure including anchors and aliases.

### Document API

| Method | Description |
|--------|-------------|
| `root()` | Get root node ID |
| `node(id)` | Get node by ID |
| `deinit()` | Free document memory |

### Node Types

```zig
pub const Node = union(enum) {
    s: struct { meta: NodeMeta, style: ScalarStyle, v: []const u8 },  // Scalar
    q: struct { meta: NodeMeta, items: []NodeId },                    // Sequence
    m: struct { meta: NodeMeta, items: []struct { k: NodeId, v: NodeId } }, // Mapping
    a: []const u8,                                                     // Alias
};
```

## Value Resolution

Resolve document graphs to typed values.

### resolveToValue

```zig
const value = try yaml.resolveToValue(allocator, &doc, .{});
defer yaml.freeValue(allocator, &value);
```

### Value Type

```zig
pub const Value = union(enum) {
    null,
    bool: bool,
    int: i64,
    big_int: []const u8,  // Integer exceeding i64, as `-?[1-9][0-9]*`
    float: f64,
    inf_pos,              // Positive infinity
    inf_neg,              // Negative infinity
    nan,                  // Not a number
    str: []const u8,
    seq: []Value,
    map: []struct { k: Value, v: Value },
};
```

### Errors

`resolveToValue` returns:

| Error | Cause |
|-------|-------|
| `error.UndefinedAnchor` | An alias without an anchor of that name before it |
| `error.AliasCycle` | An alias inside of the node that it means |
| `error.InvalidTaggedScalar` | A scalar tagged `!!null`, `!!bool`, `!!int` or `!!float` whose text is no value of that type in the selected schema, such as `!!int x` |
| `error.IntegerTooLong` | A hexadecimal, octal or binary integer that does not fit an `i64` and has more than 1024 digits |
| `error.MaxNodesExceeded`, `error.MaxDepthExceeded`, `error.MaxExpansionExceeded` | A limit of the [parse options](#parse-options) |

`!!int` also accepts leading zeros and `_` between digits. In the failsafe
schema, the typed tags read the notations of the core schema.

### Block scalars

A literal (`|`) or folded (`>`) block scalar keeps its last line break and the
empty lines before its text:

| Document | Value |
|----------|-------|
| `"\|\n\n  text\n\n"` | `"\ntext\n"` |
| `"\|-\n\n  text\n\n"` | `"\ntext"` |
| `"\|+\n\n  text\n\n"` | `"\ntext\n\n"` |

## Emitter

Convert values back to YAML text.

### dumpAll

```zig
const output = try yaml.dumpAll(allocator, &.{value}, .{
    .indent = 2,
    .doc_start = true,
    .doc_end = true,
    .collection_style = .block,
    .quote_style = .minimal,
});
defer allocator.free(output);
```

### EmitOptions

| Option | Type | Default | Description |
|--------|------|---------|-------------|
| `indent` | u8 | 2 | Spaces per indent level, at least 1 |
| `doc_start` | bool | true | Include `---` marker |
| `doc_end` | bool | true | Include `...` marker |
| `collection_style` | CollectionStyle | .block | block, flow_simple, flow |
| `quote_style` | QuoteStyle | .minimal | minimal, single, double |
| `blank_lines_between_keys` | bool | false | Add blank lines |

`dumpAll` returns `error.InvalidIndent` for `indent = 0`, `error.InvalidInteger`
for a `big_int` whose text is not `-?(0|[1-9][0-9]*)`, and `error.InvalidUtf8`
for a string that is not valid UTF-8. Values from `resolveToValue` never cause
the last two.

Block output of deeply nested values is large, because every line repeats the
indentation: a document of 1 MB with a depth of 190 becomes about 190 MB. Use
`.collection_style = .flow` for such values, or lower `max_depth` when reading
untrusted input.

## Schema Selection

### Available Schemas

| Schema | Description |
|--------|-------------|
| `.failsafe` | All scalars remain as strings |
| `.json` | JSON-compatible types (null, bool, int, float) |
| `.core` | Full YAML 1.2.2 core schema (default) |
| `.yaml11` | YAML 1.1 compatibility mode |

The schema applies to plain scalars only. Quoted (`'...'`, `"..."`), literal
(`|`) and folded (`>`) scalars, and scalars tagged `!`, are strings in every
schema: `port: "8080"` is the string `8080`, which `yaml.schema.int` rejects. A
specific tag still applies: `!!int "8080"` is an integer.

### Schema Differences

| Value | Core | YAML 1.1 |
|-------|------|----------|
| yes/no | string | bool |
| on/off | string | bool |
| 0755 | string | int(493) octal |
| 1:30:00 | string | int(5400) |

## Validation

Validate values against schemas.

### Schema Types

```zig
const yaml = @import("yaml");

// Primitives
yaml.schema.any
yaml.schema.@"null"
yaml.schema.@"bool"
yaml.schema.int
yaml.schema.float
yaml.schema.str

// Combinators
yaml.schema.optional(inner_schema)
yaml.schema.seqOf(item_schema)
yaml.schema.mapOf(key_schema, value_schema)
yaml.schema.intRange(min, max)
yaml.schema.stringEnum(values)
yaml.schema.object(fields)
```

### Example

```zig
const port_schema = yaml.schema.intRange(1, 65535);
const server_schema = yaml.schema.object(&.{
    .{ .name = "host", .schema = &yaml.schema.str, .required = true },
    .{ .name = "port", .schema = &port_schema, .required = true },
});

var result = try yaml.validateValue(allocator, value, server_schema);
defer result.deinit(allocator);

if (!result.valid) {
    for (result.errors) |err| {
        std.debug.print("Error at {s}: {s}\n", .{ err.path, err.message });
    }
}
```

## JSON Conversion

Convert YAML values to JSON.

```zig
const json = try yaml.toJson(allocator, value, .{
    .pretty = true,
    .indent = "  ",
});
defer allocator.free(json);
```

`toJson` and `toJsonArray` return an error for what JSON cannot represent:

| Error | Cause |
|-------|-------|
| `error.InvalidFloat` | NaN or infinity as a value |
| `error.InvalidInteger` | A `big_int` whose text is not `-?(0\|[1-9][0-9]*)` |
| `error.InvalidUtf8` | A string that is not valid UTF-8 |
| `error.UnsupportedKey` | A sequence, mapping, NaN or infinity as a key |
| `error.DuplicateKey` | Two keys of a mapping with the same text in JSON |

Every key is a string in JSON. Keys that `unique_keys` accepts as different can
therefore have the same text: `1` and `"1"`, `null` and `"null"`, or `true` and
`'true'`.

## Comptime Parsing

Parse YAML at compile time for embedded configuration.

```zig
const config = comptime yaml.comptimeParse(@embedFile("config.yaml"));
const name = config.get("name").?.asString().?;
```

It reads block and flow collections, and plain and quoted scalars on one line,
with the types of the core schema. Floats, and integers that do not fit an `i64`,
are strings with their text. Everything else is a compile error: anchors,
aliases, tags, directives, block scalars, scalars over several lines, keys with
`?` or that are collections, `[a: b]`, duplicate keys and more than one document.

## Error Handling

### ParseError

```zig
pub const ParseError = struct {
    code: ErrorCode,
    line: u32,
    col: u32,
    offset: usize,
    context: []const u8,

    pub fn message(self: ParseError) []const u8;
    pub fn formatBuf(self: ParseError, buf: []u8) []const u8;
};
```

### Error Codes

| Code | Description |
|------|-------------|
| `unexpected_token` | Unexpected token in input |
| `invalid_escape` | Invalid escape sequence |
| `unterminated_string` | Unclosed string |
| `undefined_anchor` | Reference to undefined anchor |
| `duplicate_key` | Duplicate mapping key |
| `tab_in_indentation` | Tab used for indentation |
| `max_depth_exceeded` | Nesting too deep |
| `max_nodes_exceeded` | Too many nodes |
| `max_aliases_exceeded` | Too many aliases |
| `input_too_large` | Input exceeds size limit |
| `scalar_too_large` | Scalar exceeds size limit |

### Error Formatting

```zig
// Format to allocated string
const msg = try yaml.formatError(allocator, err);
defer allocator.free(msg);

// Format to a std.Io.Writer
var buffer: [256]u8 = undefined;
var stderr = std.Io.File.stderr().writer(io, &buffer);
try yaml.writeError(&stderr.interface, err);
try stderr.interface.flush();
```

## Parse Options

| Option | Type | Default | Description |
|--------|------|---------|-------------|
| `schema` | Schema | .core | Schema for type resolution |
| `unique_keys` | bool | true | Reject scalar keys with the same value, such as `1` and `0x1`; `1` and `"1"` are different keys here, but not in `toJson` |
| `max_bytes` | usize | 8 MB | Maximum input size |
| `max_depth` | u16 | 200 | Maximum nesting depth |
| `max_nodes` | u32 | 1,000,000 | Maximum node count |
| `max_aliases` | u32 | 5,000 | Maximum alias count |
| `max_scalar_bytes` | usize | 1 MB | Maximum scalar size |

Two limits follow from these options:

- Nesting never exceeds 1024 levels (`yaml.limits.hard_max_depth`), also with a
  larger `max_depth`, because composing and resolving use the native stack.
- Expansion adds at most `max(max_bytes, max_scalar_bytes)` bytes. This applies
  to the scalar text that `resolveToValue` copies for the aliases of a document
  (`error.MaxExpansionExceeded`), and to the `%TAG` prefixes longer than 18 bytes
  added to the tags of a stream (`input_too_large`).

Memory is a multiple of the input. Plan for 200 times the size of an untrusted
input: `loadAll` needs about 150 times for a stream of empty documents (`---`
lines), and `loadAll` with `resolveToValue` about 130 times for a flow sequence
of empty pairs (`[? ,? ,...]`). `max_nodes` bounds this as well, because these
inputs have a node for every 2 to 4 bytes. Lower `max_bytes` and `max_nodes` where
memory is scarce.

## Generating Full Documentation

```bash
# Generate HTML documentation
zig build docs

# View it at http://localhost:8000. A browser cannot load it from a file.
python3 -m http.server --directory zig-out/docs
```

The generated documentation includes full API details from doc comments in the source code.
