# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Breaking changes

These change values or errors for existing documents and callers.

Requirements:

- The minimum version of Zig is 0.16.0 (ENG-8265). Before, the package named
  0.15.1, but only programs that just parse and write could be built with it: the
  thread pool needs 0.16.0.

Types of scalars:

- Quoted (`'...'`, `"..."`), literal (`|`) and folded (`>`) scalars and scalars
  tagged `!` now always resolve to strings, for keys and values, in every schema
  (ENG-8166). Before, `"8080"`, `"true"`, `"null"`, `"1.10"` and `""` became an
  integer, a boolean, null, a float and null. Callers that read a quoted number
  or boolean as `.int`, `.float` or `.bool`, or validate it with
  `yaml.schema.int`, must remove the quotes in the document, tag the value
  (`!!int "8080"`), or convert the string themselves.
- `resolveToValue` returns the new `error.InvalidTaggedScalar` for a scalar
  tagged `!!null`, `!!bool`, `!!int` or `!!float` whose text is no value of that
  type (ENG-8168, ENG-8176). Before, `!!null x` was null, `!!bool x` false, and
  `!!int x` a `big_int` with the text `x`.
- `!!bool`, `!!int`, `!!float` and `!!null` read the notations of the selected
  schema: `!!bool yes` is true and `!!int 010` is 8 in YAML 1.1, and
  `!!bool True` is an error in the JSON schema (ENG-8176). `!!float 3` is the
  float 3 (ENG-8168); before, it was an empty string.
- `big_int` holds canonical decimal text (`-?[1-9][0-9]*`): `+` and leading zeros
  are removed, and `0x`, `0o` and `0b` numbers are converted (ENG-8176). With
  more than 1024 digits, these return the new `error.IntegerTooLong`.
- Integers that do not fit an `i64` are `big_int` in YAML 1.1 as well. Before,
  they were strings (ENG-8176).
- Numbers with a fraction or exponent and `_`, such as `1_0.5`, are strings in
  the core schema. Only YAML 1.1 has them (ENG-8176).

Text of scalars:

- A literal or folded block scalar keeps its last line break, as YAML 1.2.2
  section 8.1.1.2 requires (ENG-8168), and the empty lines before its text
  (ENG-8177). Before, they were removed. Use `|-` or `>-` to remove the last line
  break.
- Lines of quoted scalars are folded as the specification says: white space
  around a line break is removed, a line break directly after the opening quote
  becomes a space, and empty lines are kept (ENG-8175).
- `%xx` escapes in tags are decoded (ENG-8175).

Structure and errors:

- Every token that cannot stand where it is read is an error, such as `a: b: c`,
  `a: - b`, or a line that is indented differently than the nodes around it.
  Before, many of them were ignored or gave other documents (ENG-8167,
  ENG-8175).
- A key without `?` is on one line and has at most 1024 characters (ENG-8175).
- A plain scalar cannot start with `@`, `` ` ``, `%`, `,` or `]` (ENG-8175). Put it
  in quotes.
- A tag has only the characters of the specification (ASCII letters, digits,
  `%xx` escapes and ``-#;/?:@&=+$_.~*'()``), a tag handle only letters, digits and
  `-`, and white space has to follow a tag. Before, `!!int"5"` was an empty value
  with the tag `int"5"` (ENG-8203).
- A comment needs white space before its `#`, also after `]`, `}` or a quote
  (ENG-8175).
- An alias means the last node before it with that anchor. Before, it was the
  last one in the document, also when it came after the alias. An alias before
  its anchor now is `error.UndefinedAnchor` (ENG-8175).
- `unique_keys` compares the values of scalar keys: `0x1` and `1`, or `~` and
  `null`, are the same key, and an alias counts as the scalar it means
  (ENG-8176). `1` and `"1"` are different keys: the first is an integer, the
  second a string (ENG-8166).
- Aliases and `%TAG` prefixes may add at most `max(max_bytes, max_scalar_bytes)`
  bytes. `resolveToValue` can return the new `error.MaxExpansionExceeded`
  (ENG-8167).

Output and API:

- `loadAllFromFile` takes a `std.Io` after the allocator, and `loadAllFromReader`
  and `streamEventsFromReader` a `*std.Io.Reader`. None of them compiled with Zig
  0.16. For more than `max_bytes` bytes they return `error.InputTooLarge`
  (ENG-8269).
- `toJson` and `toJsonArray` return `error.DuplicateKey` when two keys of a
  mapping have the same text in JSON, such as `1` and `"1"`. Before, they wrote
  the key twice (ENG-8166).
- `toJson`, `toJsonArray`, `dumpAll` and `debugJsonValue` return the new
  `error.InvalidInteger` for a `big_int` whose text is not a decimal number
  (ENG-8176).
- `dumpAll`, `toJson`, `toJsonArray` and `debugJsonValue` return the new
  `error.InvalidUtf8` for a string that is not valid UTF-8, and `dumpAll` the new
  `error.InvalidIndent` for `indent = 0`. Before, they wrote text that could not
  be read, or that had another structure (ENG-8203).
- The scanner (`yaml.scanner`) gives a `key` token before every key, also without
  `?`, and the resolved tag as the value of a `tag` token. `ValueIndicatorResult`
  is removed (ENG-8175).
- `comptimeParse` refuses what it cannot read with a compile error, such as
  anchors, tags, block scalars, scalars over several lines and duplicate keys
  (ENG-8177). It types plain scalars like the core schema: `0x1F` is 31 and
  `0755` a string.

### Added

- Flow collections, and scalars with an anchor, a tag or an alias, can be keys of
  block mappings: `[a]: b`, `&x a: b`, `*x : b` (ENG-8175).
- `Document.aliasTarget` gives the node that an alias means, and
  `Document.schema` the schema with which a document was read (`yaml.composer`)
  (ENG-8175, ENG-8176).
- `zig build examples` builds and runs the programs in `examples/`, also as a part
  of `zig build test`, and `zig build docs` generates the API documentation
  (ENG-8268).

### Changed

- The thread pool is a lazy dependency: Zig downloads it only when it is used, so
  not with `-Dthread-pool=false`. To download it in advance, use
  `zig build --fetch=all`; `zig build --fetch` leaves it out (ENG-8268).
- `dumpAll` and `toJson` write strings faster: they copy runs of characters that
  need no escape at once. Only strings in which about every other character needs
  an escape take up to a quarter longer (ENG-8269).

### Fixed

- **Wrong results in the releases 0.1.2 to 0.1.12**: `yaml.parallel` left out
  items without an error (ENG-8273).
  - `parallelMapArray` did not write the last `length % 64` results for lengths
    over 2,048 that are not a multiple of 64. They kept what was in memory.
  - `parallelReduce` left out the last `length % 64` items for lengths over
    32,768 that are not a multiple of 64: the sum of 100,000 items had 99,968.
  - `parallelReduce` used `initial` once more for each part from 512 items on. The
    result was wrong unless `initial` was neutral, such as 0 for a sum.
  - Both left out whole parts, from 32 and 512 items on, when the thread pool was
    nearly full because of other work, or when another thread shut the pool down
    with `.cancel_pending`. After any shutdown, they could crash.
- `loadAllFromFile`, `loadAllFromReader` and `streamEventsFromReader` work with
  Zig 0.16. A test now compiles every public declaration (ENG-8269).
- `dumpAll`, `toJson` and `debugJsonValue` write the `big_int` `-0` as `0`, which
  JSON readers do not take for a float (ENG-8269).
- The programs in `examples/` and `zig build bench-parallel` could not be built
  with Zig 0.16 (ENG-8268).
- `yaml.schema.any`, `null`, `bool`, `int`, `float` and `str` have the type
  `yaml.ValidationSchema`, so that `&yaml.schema.str` can be the schema of a field
  as documented. Before, that was a compile error (ENG-8268).
- With `-Dthread-pool=false`, the tests could not be built, and using
  `yaml.parallel` failed inside of the package. The tests now run without the
  thread pool, also in CI, and `yaml.parallel` is a compile error that names the
  option (ENG-8265).
- `dumpAll` wrote block collections inside of flow collections with
  `.collection_style = .flow_simple`, and broke lines inside of keys with
  `max_line_width`, so that the output could not be read again (ENG-8203).
- `dumpAll` and `toJson` write U+0080 to U+009F, U+2028, U+2029, U+FEFF, U+FFFE
  and U+FFFF as escapes. Other readers take some of them for line breaks or
  refuse them (ENG-8203).
- `comptimeParse` accepted keys with the same value in two notations (`1` and
  `0x1`, `~` and `null`) and keys of more than 1024 characters, and took a byte
  order mark for a part of the first key (ENG-8203).
- An empty value swallowed the next key (`a:\nb:` gave `{a: "b", null: null}`),
  and an empty block scalar the next line. Quotes, comments, anchors and tags
  before or around a `: ` misled the parser. Mapping keys are now found as the
  simple keys of the specification (ENG-8175).
- Text could add members or nodes of its own to the output of `toJson` and
  `dumpAll`: `!!int '1,"admin":true'` gave `{"id":1,"admin":true}`. Hexadecimal
  and octal numbers over 64 bits, and those with `+`, gave invalid JSON
  (ENG-8176).
- `dumpAll` wrote collections as keys, keys over 1024 characters, empty
  collections and strings that start with a byte order mark so that they could
  not be read again (ENG-8175).
- `debugJsonGraph` infers types with the schema of the document instead of the
  core schema, and escapes tags and anchors (ENG-8176).
- `comptimeParse` lost the keys after the first one of a mapping in a sequence,
  took `- http://h/p` for a mapping and cut `'it''s'` (ENG-8177).
- A number with two signs, such as `--1`, `0x-1` or `1:30.-5`, is a string. Some
  of them were read as numbers in YAML 1.1 and for `!!int`, and texts such as
  `--9223372036854775808` crashed `loadAll`, `resolveToValue` and `dumpAll` with
  an integer overflow (ENG-8166).
- `dumpAll` and `debugJsonValue` crashed on floats that need more than 64
  characters in decimal notation, such as `1e300`, and `toJson` returned
  `error.OutOfMemory` for them. Magnitudes from 1e16 and below 1e-5 are now
  written with an exponent (ENG-8168).
- `dumpAll` writes `1.0` as `1.0` and not as `1`, which was read as an integer,
  and writes infinite and undefined `.float` values as `.inf` and `.nan`
  (ENG-8168).
- `dumpAll` quotes strings that start with `...`, and uses double quotes for
  strings with control characters under `quote_style = .single`, where line
  breaks were lost (ENG-8168).
- `loadAll` and the streaming parser no longer leak memory when an allocation
  fails (ENG-8168).
- The indentation indicator of a block scalar counts from the parent node and not
  from its line. In `- a: |2` the scalar took the following keys as its text
  (ENG-8168).
- `comptimeParse` reads quoted scalars in flow collections without the quotes and
  also with `,`, `]` or `}` in them, and no longer takes a quoted scalar with a
  colon, such as `"a: 1"`, for a mapping (ENG-8168).
- `debugJsonGraph` and `debug_json.getResolvedTag` give the type that the
  resolver gives. They differed for texts such as `Null` and `0x1F` in the JSON
  schema and `0755` in the core schema (ENG-8168).
- The parser gave empty documents without end for inputs such as `]`
  (ENG-8167).
- Many `...` lines overflowed the native stack and crashed (ENG-8167).
- A line with many anchors or tags took quadratic time (ENG-8167).
- A single-pair mapping in a flow sequence ended before its value when that was a
  collection (`[a: [1, 2]]`), and did not end when it was empty (`[a: ]`)
  (ENG-8167).
- `debugJsonGraph` and `debug_json.getResolvedTag` report `!!str` for non-plain
  scalars and scalars tagged `!` (ENG-8166).
- The emitter quotes strings that YAML 1.1 reads as another type, such as `yes`,
  `off`, `y`, `0b101` and `1_000`, so that they are read back as strings
  (ENG-8166).

## [0.1.12] - 2026-12-21

### Changed

- Align thread-pool v0.2.12 for Geode (SONNY-6477).

## [0.1.11] - 2026-11-15

### Changed

- Converge on thread-pool v0.2.11, clearing the v0.2.9 vs v0.2.11 diamond
  in the otel dependency tree (SONNY-6630).
- CI: bump devnw/ci-catalog to v1.56.1 (interruptible scan and build jobs),
  cancel obsolete branch builds, fail fast on the first blocking job
  failure, and retire the GitLab enterprise security scanners.
- Renovate refresh of the pre-commit hooks.

## [0.1.9] - 2026-10-11

### Changed

- Converge on thread-pool v0.2.8 (Renovate dependency refresh).
- CI: run default jobs on Linux runners; create GitLab Releases with the job token.

## [0.1.8] - 2026-09-12

### Changed

- Converge thread_pool v0.2.7, fips v0.1.1, protobuf v0.1.5 (GAP-0838 diamond sync).

## [0.2.0] - 2024-12-31

### Added
- **Testing**: Comprehensive test suite with 100+ tests
  - Scanner unit tests for tokenization
  - Emitter unit tests for YAML output
  - Round-trip verification tests
  - Performance benchmarks (`zig build bench`)
- **Emitter Options**: Configurable YAML output
  - `CollectionStyle`: block, flow_simple, flow
  - `QuoteStyle`: minimal, single, double
  - `doc_start`/`doc_end`: Control document markers
  - `blank_lines_between_keys`: Spacing option
- **Schema Validation**: Runtime value validation
  - Type checking (int, str, bool, seq, map, etc.)
  - Pattern matching for strings
  - Range validation for integers
  - Composite schemas (oneOf, optional, mapOf)
- **JSON Conversion**: YAML to JSON output
  - `toJson()`: Convert values to JSON
  - Pretty-print option with configurable indent
- **Comptime Parsing**: Compile-time YAML parsing
  - `comptimeParse()`: Embed YAML config at compile time
- **Streaming API**: Memory-efficient event iteration
  - `streamEvents()`: SAX-style event parsing
  - `loadAllFromReader()`: Parse from any Reader
  - `loadAllFromFile()`: Parse from file path
- **Version Management**: Semantic versioning
  - `yaml.version`: SemanticVersion struct
  - `yaml.version_string`: Version as string
- **Error Messages**: Human-readable error descriptions
  - `ErrorCode.message()`: Get error description from code
  - `ParseError.message()`: Get error description from error struct
  - `ParseError.formatBuf()`: Format error with location to buffer
  - `ParseError.format()`: Format error to static buffer
  - `ParseError.context`: Optional context (e.g., anchor name)
  - `formatError()`: Allocate formatted error string
  - `writeError()`: Write formatted error to any writer
- **Error Details API**: Detailed error information on parse failure
  - `LoadResult`: Struct with documents and optional parse_error
  - `loadAllWithDetails()`: Load documents with error details on failure
- **Robustness Tests**: Corpus-based parser robustness testing
  - Edge cases: empty inputs, special values, nested structures
  - Malformed inputs: unterminated strings, invalid escapes, bad indentation
  - Binary data: random byte sequences
  - Unicode edge cases: BOM, surrogate pairs, overlong encodings
  - Stress tests: deep nesting, repeated patterns
- **YAML 1.1 Compatibility Mode**: Parse legacy YAML 1.1 documents
  - `Schema.yaml11`: Enable YAML 1.1 type resolution
  - Boolean literals: yes/no, on/off, y/n (case-insensitive)
  - Octal integers: 0755 (leading zero, in addition to 0o755)
  - Binary integers: 0b1010
  - Sexagesimal integers: 1:30:00 (base-60 notation)
  - Sexagesimal floats: 1:30:00.5
  - Underscores in integers: 1_000_000
- **Scanner Error Recovery**: Improved error context tracking
  - `Scanner.getErrorInfo()`: Get line, column, offset, and context of last error
  - Error context preserved for string parsing (e.g., "in double-quoted string")
  - Block scalar errors include context (e.g., "in literal block scalar")
  - Parser `setScanError()`: Captures scanner error details in ParseError

### Fixed
- Error mapping in composer (was mapping all errors to OutOfMemory)
- Added alias_cycle to error codes
- State restoration on parser errors (errdefer)
- Memory leak in validation error handling
- `\xNN` escape sequences now produce proper UTF-8 (equivalent to `\u00NN` per YAML 1.2.2 spec)
- Surrogate pair code points (U+D800-U+DFFF) rejected in `\u` escape sequences
- Invalid code points above U+10FFFF rejected in `\U` escape sequences

### Changed
- Internal ArrayList API updated for Zig 0.15.1 compatibility
- **Error Type Consolidation**: Unified error types across all components
  - New `error.zig` module with consolidated `ErrorCode`, `ParseError`, and error unions
  - Parser and yaml modules now import from shared error module
  - Added error conversion functions: `scanErrorToCode()`, `composerErrorToCode()`, `limitErrorToCode()`
  - Eliminates duplicate error type definitions between parser.zig and yaml.zig
- **Scanner Lookahead Helpers**: Extracted common lookahead patterns
  - `skipSpacesFrom()`: Skip spaces from a position
  - `skipWhitespaceFrom()`: Skip whitespace and newlines
  - `skipToEndOfLine()`: Skip to end of line
  - `skipComment()`: Skip comment to end of line
  - `isValueIndicatorAt()`: Check for value indicator (colon)
  - `skipWhitespaceAndComments()`: Skip whitespace, newlines, and comments
  - Refactored several scanner instances to use these helpers
- **Parser State Machine Documentation**: Comprehensive documentation added
  - Module-level documentation with state flow diagram
  - Detailed descriptions of all 22 parser states
  - State transition documentation
  - Events produced by the parser
- **API Documentation**: Added doc comments to public API
  - Schema enum with type resolution descriptions
  - ParseOptions with field documentation
  - loadAll(), resolveToValue(), dumpAll() with examples
  - EmitOptions with field documentation
- **Memory Efficiency Documentation**: Guidance for large documents
  - Module-level section on memory-efficient parsing
  - Parser struct documented as streaming API for bounded memory
  - Example code for event-by-event processing
  - Use cases: large log files, selective field extraction

## [0.1.0] - 2024-12-30

### Added
- Initial release
- Full YAML 1.2.2 specification compliance
- 406/406 YAML test suite tests passing
- Scanner/tokenizer with full Unicode support
- Parser with document graph representation
- Schema resolver (failsafe, json, core)
- Canonical emitter
- Anchor and alias support
- Block and flow collections
- Block scalars (literal and folded)
- Tag handling (verbatim and shorthand)
- Multi-document streams
