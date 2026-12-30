# JsonBeef

A JSON (RFC 8259) parser and writer for the [Beef programming language](https://www.beeflang.org/):
strictly correct by default, fast, with located diagnostics, format-preserving edits, and opt-in
JSONC, JSON5, JSON Lines, and JSON Patch support.

- **Spec-compliant.** Passes the JSONTestSuite, JSON_checker, nativejson, simdjson, JSON5,
  RFC 8785, and `parse-number-fxx` test suites — from memory, streams, and byte-by-byte push feeds —
  validating UTF-8, escapes, surrogate pairs, and exact numbers with no flags.
- **Fast across every mode.** Parses documents at 1,000–2,500 MB/s on common real-world files,
  streams tokens with zero per-token allocation (`JsonReader`), queries selectively (`Find`,
  `SkipValue`, `ReadRaw`), and binds directly into Beef types ([Performance](#performance)).
- **Format-preserving edits.** With `JsonMetadataMode.PreserveStyle` (including JSONC and JSON5),
  files round-trip byte for byte, regenerating only edited values while keeping comments,
  indentation, trailing commas, and number/string spellings.
- **Compile-time typed mapping.** `[JsonObject]` generates reading straight from `JsonReader` (no
  DOM in between), writing to `JsonWriter`, and in-place updates on `JsonNode`, including
  polymorphism and custom converters.
- **Located errors and source positions.** Parse errors carry `file:line:column` (plus JSON Pointer
  paths in typed reads); `JsonMetadataMode.Positions` records source ranges on every value and
  member name, and `CollectErrors` reports every syntax error in one pass.
- **Bounded on untrusted input.** Iterative parsing (no recursion stack on raw JSON) and
  `JsonReadConfig.Untrusted` for one-line input, depth, node, member, string, number, and token
  limits.

The sibling of [TomlBeef](https://github.com/mdsitton/TomlBeef),
[XmlBeef](https://github.com/mdsitton/XmlBeef), [KdlBeef](https://github.com/mdsitton/KdlBeef)
and [YamlBeef](https://github.com/mdsitton/YamlBeef), built on
[FormatCore](https://github.com/mdsitton/FormatCore). See
[docs/architecture.md](docs/architecture.md) and [docs/status.md](docs/status.md).

## Installation

Add JsonBeef to your workspace and to the project that uses it (a local `{Path = "../JsonBeef"}`
works too):

```toml
# BeefSpace.toml
[Projects]
MyApp = {Path = "."}
JsonBeef = {Git = "https://github.com/mdsitton/JsonBeef.git"}
```

```toml
# BeefProj.toml
[Dependencies]
corlib = "*"
JsonBeef = {Git = "https://github.com/mdsitton/JsonBeef.git"}
```

BeefBuild fetches [FormatCore](https://github.com/mdsitton/FormatCore) automatically on the first
build. Linux x64 and Windows x64 are both tested.

## Quick start

Given a `scene.json` describing a camera and boxes in a test scene:

```json
{
  "name": "Cornell Box",
  "exposure": 1.25,
  "camera": {
    "position": [0.0, 1.5, 4.5],
    "fovDegrees": 55
  },
  "boxes": [
    { "name": "floor", "roughness": 0.85, "albedo": [0.7, 0.7, 0.7] },
    { "name": "pillar", "roughness": 0.3, "albedo": [0.2, 0.6, 0.85] }
  ]
}
```

read it into a `JsonDocument`, chain lookups with defaults, and walk arrays and object members:

```beef
using System;
using JsonBeef;

let doc = scope JsonDocument();
if (doc.ReadFile("scene.json") case .Err(let error))
{
	Console.Error.WriteLine($"{error}");            // scene.json:4:18: ...
	return;
}

StringView name = doc.Root["name"].GetString("Untitled");
double exposure = doc.Root["exposure"].GetDouble(1.0);
double fov = doc.Root["camera"]["fovDegrees"].GetDouble(60.0);
Console.WriteLine($"{name}: exposure={exposure}, fov={fov}");

for (let item in doc.Root["boxes"].Children)
{
	StringView boxName = item["name"].GetString();
	double roughness = item["roughness"].GetDouble(0.5);
	let albedo = item["albedo"];
	double r = albedo[0].GetDouble();
	double g = albedo[1].GetDouble();
	double b = albedo[2].GetDouble();
	Console.WriteLine($"  {boxName}: roughness={roughness}, albedo=({r}, {g}, {b})");
}

for (let member in doc.Root["camera"].Members)
	Console.WriteLine($"camera.{member.Name} ({member.Value.Kind})");
```

`JsonParseError` owns nothing and needs no cleanup. In a method that returns
`Result<void, JsonParseError>`, `Try!(doc.ReadFile("scene.json"))` propagates errors directly, as
the examples below do.

## Reading documents

`JsonDocument` reads from text (`Read(StringView)`), a `Stream` (`Read(Stream)`), or a file
(`ReadFile(StringView)`). Values are lightweight `JsonNode` handles viewing the document's storage:
they stay valid until the document is cleared, read again, or deleted (and removing a node
invalidates handles to it and its subtree; check `IsValid`).

Chained lookups (`doc.Root["a"]["b"][0]`), `Is*` tests, `TryGet*`, and `Get*(fallback)` accept
invalid handles safely and return `false` or the fallback. `Kind`, `Count`, and `Name` require a
valid handle. Every scalar type has checked and fallback getters: `TryGetString`/`GetString`,
`TryGetInt64`/`GetInt64`, `TryGetUInt64`/`GetUInt64`, `TryGetDouble`/`GetDouble`, and
`TryGetBool`/`GetBool`. Objects keep every member in document order; lookups by name find the last
one and automatically hash-index objects with more than 16 members.

### JSON Pointer lookups

Look up nested values directly with RFC 6901 pointers using `At` (returns an invalid handle on
failure) or `Find` (returns `Result<JsonNode, JsonPointerError>`):

```beef
// Against scene.json above:
double cameraZ = doc.Root.At("/camera/position/2").GetDouble();   // 4.5

switch (doc.Root.Find("/boxes/1/name"))
{
case .Ok(let node):
	Console.WriteLine(node.GetString());                          // pillar
case .Err(let error):
	Console.Error.WriteLine($"pointer error: {error}");
}
```

Use `~0` for `~` and `~1` for `/` in pointer tokens (or `JsonPointer.AppendToken` to escape a key).

### Source positions and collecting errors

Read with `JsonMetadataMode.Positions` when your own semantic checks need `file:line:column`
locations on individual values or member names. Given `credits.json`:

```json
{
  "components": [
    { "name": "FormatCore", "spdx": "MIT", "version": "0.1.7" },
    { "name": "zlib", "version": "1.3.1" }
  ]
}
```

both `TryGetSourceRange` (value span) and `TryGetNameRange` (member-name span) return a
`JsonSourceRange` whose `ToString` formats as `source:line:column`:

```beef
let doc = scope JsonDocument();
doc.ReadConfig.MetadataMode = .Positions;
if (doc.ReadFile("credits.json") case .Err(let error))
{
	Console.Error.WriteLine($"{error}");
	return;
}

for (let entry in doc.Root["components"].Children)
{
	StringView name = entry["name"].GetString("<unnamed>");
	if (!entry["spdx"].IsString)
	{
		if (entry.TryGetSourceRange(let range))
			Console.Error.WriteLine($"{range}: component \"{name}\" is missing an \"spdx\" license");
	}
}
// credits.json:4:5: component "zlib" is missing an "spdx" license
```

`ReadFile` fills `SourceName` from the file path automatically when `config.SourceName` is empty;
for in-memory text, pass `JsonReadConfig() { MetadataMode = .Positions, SourceName = "credits.json" }`
to `doc.Read`.

**Collecting every syntax error** (for editors, hot reload, and linters): enable `CollectErrors` so
the reader recovers past syntax errors and keeps reading. `doc.Errors` lists every error, and the
parts that parsed cleanly remain in `doc.Root`:

```beef
let doc = scope JsonDocument();
doc.ReadConfig.CollectErrors = true;
if (doc.ReadFile("broken.json") case .Err)
{
	for (let error in doc.Errors)
		Console.Error.WriteLine($"{error}");
}
```

`JsonParseError.mMessage` views a per-thread buffer (or the document's storage for `doc.Errors`).
Copy `mMessage`, call `error.Detach()`, or construct a `JsonDiagnostic` when keeping errors beyond
the next failing call or past the document's lifetime.

### Dialects and read settings

Pass a `JsonReadConfig` preset (`.Default`, `.Jsonc`, `.Json5`, `.Strict`, `.Untrusted`) or set
fields directly:

| Setting | Default | What it does |
|---|---|---|
| `Dialect` | `.Json` | `.Json` (RFC 8259) or `.Json5` (unquoted keys, single quotes, hex numbers, `Infinity`/`NaN`, comments, trailing commas) |
| `Comments` | off | Accepts `//` and `/* */` comments (on in `.Jsonc` and `.Json5`) |
| `TrailingCommas` | off | Accepts one trailing comma in arrays and objects (on in `.Jsonc` and `.Json5`) |
| `DuplicateNames` | `.KeepAll` | `.KeepAll` (lookup finds last), `.LastWins`, `.FirstWins`, or `.Error` (on in `.Strict` and `.Untrusted`) |
| `AllowBom` | on | Skips one leading UTF-8 BOM (off in `.Strict`) |
| `AllowNonFiniteNumbers` | off | Accepts `NaN`, `Infinity`, and `-Infinity` |
| `IJson` | off | Enforces I-JSON (RFC 7493): rejects noncharacters, out-of-double-range numbers, and duplicate names |
| `InvalidUtf8` | `.Error` | `.Error` or `.Replace` (U+FFFD per maximal ill-formed subpart inside strings) |
| `InvalidSurrogates` | `.Error` | `.Error`, `.Replace` (U+FFFD), or `.Wtf8` (round-trips lone surrogate escapes) |
| `MetadataMode` | `.None` | `.None`, `.Positions`, or `.PreserveStyle` |
| `CollectErrors` | off | Recovers after syntax errors and records them in `doc.Errors` (up to `MaxErrors`, default 100) |

## Editing files and writing JSON

### Preserving comments and formatting (`PreserveStyle`)

Read with `JsonMetadataMode.PreserveStyle` (with `JsonReadConfig.Jsonc` or `.Json5` when comments or
trailing commas are present) to edit a hand-written file without disturbing its comments,
indentation, trailing commas, or untouched formatting. Given `settings.jsonc`:

```jsonc
// Editor preferences
{
  "theme": "dark",
  "fontSize": 13,   // points
  "recentProjects": [
    "sandbox",
  ],
  "legacyMode": true,
}
```

edit values in place and write back with `doc.Write` (or `doc.WriteFile`):

```beef
using System;
using JsonBeef;

let doc = scope JsonDocument();
var config = JsonReadConfig.Jsonc;
config.MetadataMode = .PreserveStyle;
if (doc.ReadFile("settings.jsonc", config) case .Err(let error))
{
	Console.Error.WriteLine($"{error}");
	return;
}

doc.Root["theme"].SetString("midnight");
doc.Root["fontSize"].SetNumber(14);
doc.Root["recentProjects"].Add().SetString("studio");
doc.Root.Set("autoSave").SetBool(true);             // updates if present, else appends
doc.Root.RemoveMember("legacyMode");

let output = scope String();
if (doc.Write(output) case .Err(let writeError))
{
	Console.Error.WriteLine($"{writeError}");
	return;
}
```

Output (`output`):

```jsonc
// Editor preferences
{
  "theme": "midnight",
  "fontSize": 14,   // points
  "recentProjects": [
    "sandbox",
    "studio",
  ],
  "autoSave": true,
}
```

Nodes also support `SetNull`, `SetNumber(int64 / uint64 / double)`, `SetNumberText`, `SetArray`,
`SetObject`, `InsertBefore`, `InsertAfter`, `Remove`, `Rename`, `SetValue` (deep copy from any
document), and `ValueEquals`. Pass `JsonWriteOptions` to `doc.Write(output, options)` to emit fresh
JSON instead: `.Compact` (no whitespace), `.Pretty` (two-space indented with trailing newline), or
`.Jcs` (RFC 8785 canonical JSON with UTF-16 member sorting and ECMAScript numbers).

### Building a document from scratch

```beef
let doc = scope JsonDocument();
let root = doc.CreateRoot().SetObject();
root.Add("version").SetString("1.4.0");
root.Add("installed").SetBool(true);
let archives = root.Add("archives").SetArray();
archives.Add().SetString("sdk.zip");
archives.Add().SetString("models.zip");

let output = scope String();
Try!(doc.Write(output, .Pretty));
```

Output (`output`):

```json
{
  "version": "1.4.0",
  "installed": true,
  "archives": [
    "sdk.zip",
    "models.zip"
  ]
}
```

### Streaming writes (`JsonWriter`)

When you do not need a document tree — for example, encoding protocol messages or logs directly into
a `String` — use `JsonWriter`. Misuse or invalid UTF-8 records the first error without crashing and
returns it from `Finish()`:

```beef
let json = scope String();
let writer = scope JsonWriter(json);
writer.WriteStartObject();
writer.WritePropertyName("type");
writer.WriteString("request");
writer.WritePropertyName("seq");
writer.WriteNumber(12);
writer.WritePropertyName("command");
writer.WriteString("evaluate");
writer.WritePropertyName("args");
writer.WriteStartObject();
writer.WritePropertyName("frameId");
writer.WriteNumber(0);
writer.WritePropertyName("expression");
writer.WriteString("player.health");
writer.WriteEndObject();
writer.WriteEndObject();
Try!(writer.Finish());
```

Output (`json`):

```json
{"type":"request","seq":12,"command":"evaluate","args":{"frameId":0,"expression":"player.health"}}
```

`JsonWriteOptions` controls indentation (`Indented`, `IndentText`, `NewLine`, `FinalNewline`),
escaping (`EscapeNonAscii`, `EscapeHtml`, `EscapeLineSeparators`), float formatting (`FloatFormat`),
and non-finite doubles (`NonFiniteNumbers`: `.Error`, `.Null`, or `.Tokens`).

## JSON Patch and Merge Patch

`JsonPatch.Apply` implements RFC 6902 JSON Patch atomically: if any operation fails (including a
`test` mismatch or a `MaxNodes`/`MaxDepth` limit), the target document is rolled back untouched.

Given `target.json`:

```json
{
  "server": { "host": "localhost", "port": 8080 },
  "tags": ["dev"]
}
```

and `patch.json`:

```json
[
  { "op": "test", "path": "/server/port", "value": 8080 },
  { "op": "replace", "path": "/server/port", "value": 8443 },
  { "op": "add", "path": "/tags/-", "value": "tls" }
]
```

apply the patch:

```beef
let target = scope JsonDocument();
let patch = scope JsonDocument();
if (target.ReadFile("target.json") case .Err(let error))
{
	Console.Error.WriteLine($"{error}");
	return;
}
if (patch.ReadFile("patch.json") case .Err(let error))
{
	Console.Error.WriteLine($"{error}");
	return;
}

if (JsonPatch.Apply(target, patch.Root) case .Err(let patchError))
{
	Console.Error.WriteLine($"patch failed: {patchError}");
	return;
}

let output = scope String();
target.Write(output, .Pretty).IgnoreError();
```

Result (`output`):

```json
{
  "server": {
    "host": "localhost",
    "port": 8443
  },
  "tags": [
    "dev",
    "tls"
  ]
}
```

For RFC 7396 **JSON Merge Patch** (objects merge recursively, `null` removes a member, any other
value replaces), call `JsonPatch.Merge(target, merge.Root)`. Given `merge.json`:

```json
{ "server": { "host": null, "port": 9000 }, "debug": true }
```

```beef
let merge = scope JsonDocument();
Try!(merge.ReadFile("merge.json"));
JsonPatch.Merge(target, merge.Root);
```

Result:

```json
{
  "server": {
    "port": 9000
  },
  "tags": [
    "dev",
    "tls"
  ],
  "debug": true
}
```

## Typed mapping (`[JsonObject]`)

`[JsonObject]` generates `IJsonSerializable` for classes and structs at compile time: no reflection
tables and no runtime registration. Reading goes straight from `JsonReader` into your fields with no
document built in between; writing streams to `JsonWriter`, or updates a `JsonNode` in place.

### Reading and writing objects

Given `server.json`:

```json
{
  "hostName": "api.example.com",
  "port": 8080,
  "logLevel": "info",
  "tags": ["web", "eu"],
  "limits": {
    "workers": 8,
    "queue": 256
  },
  "sampleRate": 0.25
}
```

declare matching Beef types:

```beef
using System;
using System.Collections;
using JsonBeef;

enum LogLevel { Debug, Info, Warn }

[JsonObject(Naming = .CamelCase)]
class ServerConfig
{
	[JsonRequired]
	[JsonAlias("host")]
	public String HostName ~ delete _;

	public uint16 Port = 8080;                          // range-checked; kept if absent
	public LogLevel LogLevel = .Info;
	public List<String> Tags ~ DeleteContainerAndItems!(_);
	public Dictionary<String, int32> Limits ~ DeleteDictionaryAndKeys!(_);
	public double? SampleRate;

	[JsonIgnore]
	public int ActiveConnections;
}
```

Read, modify, and write back with `JsonSerializer`:

```beef
let server = scope ServerConfig();
if (JsonSerializer.ReadFile("server.json", server) case .Err(let error))
{
	Console.Error.WriteLine($"{error}");
	return;
}

server.Port = 8443;
server.Tags.Add(new String("tls"));

let output = scope String();
if (JsonSerializer.Write(server, output, .Pretty) case .Err(let writeError))
{
	Console.Error.WriteLine($"{writeError}");           // or JsonSerializer.WriteFile(server, "server.json", .Pretty)
	return;
}
```

Written JSON (`output`):

```json
{
  "hostName": "api.example.com",
  "port": 8443,
  "logLevel": "info",
  "tags": [
    "web",
    "eu",
    "tls"
  ],
  "limits": {
    "workers": 8,
    "queue": 256
  },
  "sampleRate": 0.25
}
```

Type, range, enum, required-member, and converter errors carry both the file location and the JSON
Pointer path to the failing value (for example, `"workers": "many"` on line 7):

```
server.json:7:16: /limits/workers: Expected an integer, found the string "many"
```

### Updating a `PreserveStyle` document in place

Instead of rewriting a file from scratch, read it into a `PreserveStyle` document, bind with
`JsonSerializer.Read(doc.Root, obj)`, and write back into the node with `obj.JsonWrite(doc.Root)`.
Unchanged values, comments, formatting, and members not mapped by any field stay untouched.

Given `server.jsonc`:

```jsonc
// Production HTTP server
{
  "host": "api.example.com",
  "port": 8080, // default port
  "logLevel": "info",
  "notes": "managed by ops",
}
```

and a type with `OmitNulls = true` (so unset nullable fields are not added):

```beef
[JsonObject(Naming = .CamelCase, OmitNulls = true)]
class EditableServer
{
	[JsonRequired]
	[JsonAlias("host")]
	public String HostName ~ delete _;

	public uint16 Port = 8080;
	public LogLevel LogLevel = .Info;
	public List<String> Tags ~ DeleteContainerAndItems!(_);
}

let doc = scope JsonDocument();
var config = JsonReadConfig.Jsonc;
config.MetadataMode = .PreserveStyle;
if (doc.ReadFile("server.jsonc", config) case .Err(let error))
{
	Console.Error.WriteLine($"{error}");
	return;
}

let server = scope EditableServer();
if (JsonSerializer.Read(doc.Root, server) case .Err(let error))
{
	Console.Error.WriteLine($"{error}");
	return;
}
server.Port = 8443;

let updated = scope String();
if (server.JsonWrite(doc.Root) case .Ok)
	doc.Write(updated).IgnoreError();
```

Written JSONC (`updated`) — the alias `"host"` is renamed to `"hostName"`, `"port"` updates in
place beside its comment, and `"notes"` stays intact:

```jsonc
// Production HTTP server
{
  "hostName": "api.example.com",
  "port": 8443, // default port
  "logLevel": "info",
  "notes": "managed by ops",
}
```

### Polymorphism and custom converters

Use `Discriminator` on a base class to dispatch to `[JsonObject]` subclasses, and implement
`IJsonConverter<T>` for custom representations such as `[x, y, z]` vectors.

Given `lights.json`:

```json
{
  "lights": [
    {
      "kind": "point",
      "position": [0.0, 2.5, 1.0],
      "range": 12.0
    },
    {
      "kind": "spot",
      "position": [0.0, 4.0, 3.0],
      "innerDegrees": 20.0,
      "outerDegrees": 45.0
    }
  ]
}
```

declare the converter and class hierarchy:

```beef
struct Vec3
{
	public float X, Y, Z;
}

[JsonConverter(typeof(Vec3))]
struct Vec3Json : IJsonConverter<Vec3>
{
	public static Result<void, JsonParseError> Read(JsonReader reader, ref Vec3 target)
	{
		if (reader.TokenType != .StartArray)
			return .Err(JsonBind.Mismatch(reader, "an array [x, y, z]"));
		Try!(reader.Next());
		target.X = (float)Try!(reader.GetDouble());
		Try!(reader.Next());
		target.Y = (float)Try!(reader.GetDouble());
		Try!(reader.Next());
		target.Z = (float)Try!(reader.GetDouble());
		if (Try!(reader.Next()) != .EndArray)
			return .Err(JsonBind.Mismatch(reader, "the end of [x, y, z]"));
		return .Ok;
	}

	public static void Write(Vec3 value, JsonWriter writer)
	{
		writer.WriteStartArray();
		writer.WriteFloat(value.X);
		writer.WriteFloat(value.Y);
		writer.WriteFloat(value.Z);
		writer.WriteEndArray();
	}
}

[JsonObject(Discriminator = "kind", Naming = .CamelCase)]
abstract class Light
{
	public Vec3 Position;
}

[JsonObject(TypeName = "point", Naming = .CamelCase)]
class PointLight : Light
{
	public float Range;
}

[JsonObject(TypeName = "spot", Naming = .CamelCase)]
class SpotLight : Light
{
	public float InnerDegrees;
	public float OuterDegrees;
}

[JsonObject(Naming = .CamelCase)]
class LightRig
{
	public List<Light> Lights ~ DeleteContainerAndItems!(_);
}
```

Read and inspect the typed subclasses:

```beef
let rig = scope LightRig();
Try!(JsonSerializer.ReadFile("lights.json", rig));
for (let light in rig.Lights)
{
	let spot = light as SpotLight;
	if (spot != null)
		Console.WriteLine($"spot at ({spot.Position.X}, {spot.Position.Y}, {spot.Position.Z}), outer={spot.OuterDegrees}");
}
```

Reading finds the discriminator anywhere in the object; writing always emits it first (`"kind"`).

### Attributes and lifetimes

Supported field types are `bool`, integers (range-checked; `1.0` is not an integer), `float` and
`double`, `String`, enums, `T?` of a scalar or struct, converter types, nested `[JsonObject]`
classes and structs, and `List` / `Dictionary` (with `String`, integer, or enum keys) nested to any
depth.

| Attribute | What it does |
|---|---|
| `[JsonObject(Naming = ...)]` | Generates `IJsonSerializable`; `Naming` is `.AsDeclared` (default), `.CamelCase`, `.PascalCase`, `.SnakeCase`, `.KebabCase`, or `.Lower` |
| `[JsonObject(Strict = true)]` | Fails when the input contains a member no field maps |
| `[JsonObject(OmitNulls = true)]` | Omits null fields when writing (and removes them when updating a `JsonNode`) |
| `[JsonObject(EnumsAsNumbers = true)]` | Reads and writes enums as their declared integer values instead of names |
| `[JsonObject(Discriminator = "...", TypeName = "...")]` | Polymorphic dispatch on a base class and its `[JsonObject]` subclasses |
| `[JsonName("...")]`, `[JsonAlias("...")]` | Overrides the JSON member name; accepts older names on read (repeatable) |
| `[JsonRequired]`, `[JsonIgnore]` | Fails if the member is absent; skips the field |
| `[JsonConverter(typeof(T))]`, `[JsonUseConverter(typeof(C))]` | Registers a converter globally for `T`, or selects one for a single field |

**Allocators and structs.** `JsonSerializer.Read`, `ReadFile`, and `JsonRead` accept an optional
`ITypedAllocator` (such as `scope BumpAllocator()`): every `String`, child object, and container
created during the read comes from that allocator (types read with an allocator omit `~ delete _`).
`[JsonObject]` structs with owned fields get a generated `JsonRelease()` method to free what a read
allocated.

## Streaming, on-demand queries, sequences, and push input

### Pull streaming and on-demand queries (`JsonReader`)

`JsonReader` pulls tokens from memory or a `Stream` (`reader.Reset(stream)`) without building a
document or allocating per token. `Find(pointer)` skips forward to a single RFC 6901 path while
still validating everything it passes; once positioned, read with `Next`, `ReadRaw`, `SkipValue`, or
a `[JsonObject]` type's `JsonRead(reader)`.

Given `catalog.json`:

```json
{
  "version": 4,
  "items": [
    { "id": "sword", "damage": 25 },
    { "id": "bow", "damage": 18 }
  ]
}
```

jump directly to `/items/1` without building a DOM for the rest of the file:

```beef
let reader = scope JsonReader(jsonText);
if (Try!(reader.Find("/items/1")) && reader.TokenType == .StartObject)
{
	let key = scope String();
	while (Try!(reader.Next()) != .EndObject)
	{
		if (reader.TokenType == .PropertyName)
		{
			key.Set(reader.StringValue);
			Try!(reader.Next());
			if (key == "id" && reader.TokenType == .String)
				Console.WriteLine($"id: {reader.StringValue}");
			else if (key == "damage" && reader.TryGetInt64(let dmg))
				Console.WriteLine($"damage: {dmg}");
			else
				Try!(reader.SkipValue());
		}
	}
}
```

Call `Try!(reader.ReadRaw())` at any value's first token to grab its exact validated JSON slice
(useful for forwarding a sub-object untouched or storing raw payloads).

### JSON Lines and sequences (`JsonSequenceReader`)

`JsonSequenceReader` reads multi-value inputs from memory or a `Stream` in three modes:
`.Lines` (JSON Lines / NDJSON), `.Concatenated` (`{}{}`), and `.RecordSeparated` (RFC 7464
`application/json-seq`). In `.Lines` and `.RecordSeparated`, an error on one record does not stop
the following records.

Given `telemetry.ndjson`:

```text
{"tick": 1, "ms": 4.2}
{"tick": 2, "ms": bad}
{"tick": 3, "ms": 3.9}
```

read each record straight into a `[JsonObject]` type (or call `lines.ReadDocument(doc)`):

```beef
[JsonObject(Naming = .CamelCase)]
struct TickSample
{
	public int64 Tick;
	public double Ms;
}

let lines = scope JsonSequenceReader(.Lines);
lines.SkipEmptyLines = true;
lines.Reset(ndjsonText);
bool done = false;
while (!done)
{
	switch (lines.Next())
	{
	case .Ok(let more):
		if (!more)
		{
			done = true;
			break;
		}
		var sample = TickSample();
		if (sample.JsonRead(lines.Reader) case .Err(let bindError))
			Console.Error.WriteLine($"line {lines.Index}: {lines.Locate(bindError)}");
		else
			Console.WriteLine($"tick {sample.Tick}: {sample.Ms} ms");
	case .Err(let error):
		Console.Error.WriteLine($"line {lines.Index}: {error}");   // line 2 fails; line 3 still reads
	}
}
```

### Push input (`JsonPushReader`)

When bytes arrive incrementally from a socket or non-blocking pipe, feed chunks to `JsonPushReader`
and drain tokens until `Next()` returns `JsonToken.None`, then call `Finish()` at EOF. Tokens are
emitted only once complete, so results match whole-input reading at every chunk size:

```beef
let reader = scope JsonPushReader();
while (true)
{
	let token = Try!(reader.Next());
	if (token == .None)
	{
		int count = ReceiveChunk(chunk);            // 0 at EOF
		if (count > 0)
			reader.Feed(chunk.Slice(0, count));
		else
			reader.Finish();
		continue;
	}
	if (token == .EndOfDocument)
		break;
	HandleToken(reader, token);
}
```

## Untrusted input

`JsonReadConfig.Untrusted` sets finite caps across every dimension of a read and rejects duplicate
member names (RFC 7493 I-JSON, so downstream parsers cannot disagree on which member wins). Start
from it and tighten or relax individual limits as needed:

```beef
var config = JsonReadConfig.Untrusted;
config.MaxInputBytes = 4 * 1024 * 1024;
Try!(doc.Read(payload, config));                    // JsonErrorKind.ResourceLimitExceeded over any cap
```

| Setting | Default | `Untrusted` | Applies to |
|---|---:|---:|---|
| `MaxDepth` | 1,024 | 128 | Nested arrays and objects |
| `MaxTypedDepth` | 512 | 512 | Nested objects bound by `[JsonObject]` |
| `MaxInputBytes` | none | 64 MiB | Whole input size |
| `MaxStringBytes` | none | 16 MiB | Decoded string or member name |
| `MaxNumberLength` | none | 4,096 | Raw number token length |
| `MaxHexDigits` | 4,096 | 4,096 | JSON5 hexadecimal digits beyond 64 bits |
| `MaxNodes` | none | 8,388,608 | Total values in a `JsonDocument` (and new values per `JsonPatch`) |
| `MaxMembers` | none | 1,048,576 | Members in a single object |
| `MaxTokenBytes` | none | ~16 MiB | Bytes buffered for one token on a `Stream` or `JsonPushReader` |
| `DuplicateNames` | `.KeepAll` | `.Error` | Repeated member names in the same object |

For numeric limits, `0` means unlimited.

## Performance

JsonBeef against the JSON implementations of 12 languages (48 others in the DOM track), in four
tracks that are never mixed:
parsing into a generic document (DOM), every token without a tree (streaming), into known types
(typed), and a few fields picked out of a large document (on-demand).

<p align="center"><img src="docs/benchmark-dom.svg" alt="DOM parsing throughput of JsonBeef compared with other JSON libraries" width="820"></p>

<p align="center"><img src="docs/benchmark-streaming.svg" alt="Streaming throughput of JsonBeef's JsonReader compared with other JSON pull and event parsers" width="820"></p>

<p align="center"><img src="docs/benchmark-typed.svg" alt="Typed parsing throughput of JsonBeef's [JsonObject] compared with other typed JSON mappings" width="820"></p>

<p align="center"><img src="docs/benchmark-ondemand.svg" alt="On-demand query throughput of JsonBeef's JsonReader.Find compared with other selective JSON readers" width="820"></p>

<p align="center"><img src="docs/benchmark-table.svg" alt="Full benchmark results: MB/s for every implementation on every input in every track" width="880"></p>

JsonBeef's document is second to fifth of 43–49 on most inputs, behind simdjson's DOM, ahead of
yyjson and sonic-rs on twitter (1,318 MB/s), citm_catalog (1,626) and gsoc-2018 (2,499), and behind
yyjson on the other six real-world files, the float-heavy ones most; its `JsonReader` is in jiter's class (second only to simdjson on escape-heavy text). Its weak
spots are float-heavy files, the typed mapping (7th–8th, behind glaze, sonic-rs and go-json) and
some on-demand queries; `docs/status.md` tracks them. JsonBeef checks everything as it reads (UTF-8, every escape, the number grammar) and
reads every number exactly, with no flags; several libraries in the tables round floats loosely or
reject large integers unless configured (`bench/compare/results.md` notes which).

Every implementation parses the same inputs (9 real-world files and 7 generated ones, ~39 MB) from
memory, single-threaded, on Linux x86-64, and must print the same check line as the reference
(counts of each value kind, decoded string lengths, an exact sum of every number), or its cell is
FAIL. Each harness warms up for 1 s, then samples until at least 60% of its samples are within ±10%
of their median; each cell then runs in fresh processes until 3 of them agree within ±10%, and the
median of those is reported (a cell that never settles is marked `~`). Library versions are pinned.
To reproduce, from `bench/compare/`:

```bash
./fetch.sh && ./build.sh && ./gen-inputs.py
./run.sh > results.md && ./plot.py           # every track (about 1.5 h), then docs/benchmark-*.svg
ONLY='JsonBeef.*' ./run.sh && ./plot.py      # later: remeasure only JsonBeef's columns, redraw
```

`bench/compare/results.md` has every table (MB/s, peak RSS, ns per document) and notes on each
harness.

## Building and testing

```bash
beefbuild                                     # library and JsonTester CLI
beefbuild -test                               # unit tests (Debug)
beefbuild -test -config=TestRelease           # unit tests (Release)
bash ./test-codegen.sh                        # [JsonObject] compile-time diagnostics
bash ./test-leaks.sh                          # LeakSanitizer over unit tests

bash tests/fetch-suites.sh                    # fetch pinned conformance suites, then:
bash ./test-json-suite.sh                     # JSONTestSuite, JSON_checker, nativejson, JSON5, RFC 8785
bash ./test-json-corpus.sh                    # real-world corpus + JSON Pointer / on-demand checks
bash ./test-json-numbers.sh                   # parse-number-fxx (1.4M) + ES6 (100k) number vectors
bash ./test-json-lines.sh                     # JSON Lines, concatenated, and RFC 7464 sequences
bash ./test-json-patch.sh                     # RFC 6902 JSON Patch test suite (108 enabled cases)
bash ./test-roundtrip.sh                      # PreserveStyle byte-exact round trips and random edits
```

`JsonTester` can also inspect, format, query, and patch JSON files directly:

```bash
./build/Debug_Linux64/JsonTester/JsonTester -pretty config.json
./build/Debug_Linux64/JsonTester/JsonTester -jcs config.json
./build/Debug_Linux64/JsonTester/JsonTester -pointer /server/port config.json
./build/Debug_Linux64/JsonTester/JsonTester -jsonc -collect broken.jsonc
```

## Documentation

Design, specification notes, and test-suite references are in `docs/`:

- [`docs/architecture.md`](docs/architecture.md) — how the implementation works
- [`docs/status.md`](docs/status.md) — verification baseline, feature status, open items
- [`docs/spec-reference.md`](docs/spec-reference.md) — RFC 8259 and the extensions, rule by rule, with edge cases
- [`docs/test-suites.md`](docs/test-suites.md) — the test suites and corpora
- [`docs/implementation-survey.md`](docs/implementation-survey.md) — existing implementations in Beef and
  eight other languages
- [`bench/compare/`](bench/compare/) — the four-track benchmark of the existing implementations

## License

MIT (see `LICENSE`).
