import { createHash } from "node:crypto";
import { readFileSync, writeFileSync } from "node:fs";
import { fileURLToPath } from "node:url";

// Deliberately small compiler, not a general JSON Schema implementation. Unsupported
// keywords, references, regex constructs and type shapes fail generation, never pass
// unchecked into one language. Extend the subset only with parity fixtures/tests.
// The one supported string format, safe-integer, means ASCII decimal digits whose
// value is at most 2^53-1, so JavaScript can hold the identity as a Number.
const dialect = "https://json-schema.org/draft/2020-12/schema";
const quote = JSON.stringify;
const zigQuote = (text) => '"' + [...Buffer.from(text)].map((byte) => byte === 34 || byte === 92 ? `\\${String.fromCharCode(byte)}` : byte >= 32 && byte < 127 ? String.fromCharCode(byte) : `\\x${byte.toString(16).padStart(2, "0")}`).join("") + '"';
const identifier = /^[A-Za-z][A-Za-z0-9]*$/;
function insist(ok, message) { if (!ok) throw new Error(`Contract schema: ${message}`); }
function keys(value, allowed) {
  insist(value && typeof value === "object" && !Array.isArray(value), "expected schema object");
  for (const key of Object.keys(value)) insist(allowed.includes(key), `unsupported keyword ${key}`);
}

// Anchored ASCII concatenation: literals, positive character classes/ranges and
// bounded repetitions. Variable repetition must be last: no regex backtracking,
// Unicode/engine-dependent classes or ambiguous tokenization in either validator.
export function patternTokens(pattern) {
  const endAnchor = "$(?![\\s\\S])"; // Unlike $, cannot match before a final line terminator.
  insist(typeof pattern === "string" && pattern.startsWith("^") && pattern.endsWith(endAnchor), "pattern must use strict anchors");
  const source = pattern.slice(1, -endAnchor.length); const tokens = [];
  for (let i = 0; i < source.length;) {
    let chars = "";
    if (source[i] === "[") {
      const end = source.indexOf("]", ++i); insist(end > i, "invalid character class");
      const body = source.slice(i, end); i = end + 1;
      for (let j = 0; j < body.length; j++) {
        const first = body.charCodeAt(j);
        insist(first >= 32 && first < 127 && !"^\\[]".includes(body[j]), "unsupported character class");
        if (body[j + 1] === "-") {
          const last = body.charCodeAt(j + 2);
          insist(last >= first && last < 127, "invalid character range");
          for (let byte = first; byte <= last; byte++) chars += String.fromCharCode(byte);
          j += 2;
        } else chars += body[j];
      }
    } else {
      chars = source[i++];
      insist(chars.charCodeAt(0) >= 32 && chars.charCodeAt(0) < 127 && !".\\^$|?*+(){}]".includes(chars), "unsupported pattern construct");
    }
    let min = 1, max = 1;
    if (source[i] === "{") {
      const match = /^\{([0-9]+)(?:,([0-9]+))?\}/.exec(source.slice(i));
      insist(match, "invalid repetition"); i += match[0].length;
      min = Number(match[1]); max = Number(match[2] ?? match[1]);
      insist(Number.isSafeInteger(min) && min >= 0 && max >= min && max <= 4096, "unbounded repetition");
      insist(min === max || i === source.length, "variable repetition must be final");
    }
    tokens.push({ chars: [...new Set(chars)].join(""), min, max });
  }
  insist(tokens.length > 0, "empty pattern"); return tokens;
}

// The hub command table. Every row names its argument and result definitions and
// the policy columns that the runtime derives authorization and failure guidance
// from. The command and subagent-read enums are generated from it, never authored.
const commandColumns = {
  failure: ["read", "read_paged", "saved", "terminal", "login", "login_answer", "explicit"],
  hub: ["required", "optional"],
  task: ["never", "started", "any"],
  scope: ["chatId", "parentChatId"],
};

export function compileSchema(schema) {
  keys(schema, ["$schema", "$id", "$ref", "$defs", "commands"]);
  insist(schema.$schema === dialect && typeof schema.$id === "string", "unsupported dialect/identity");
  insist(schema.$defs && Object.keys(schema.$defs).length > 0, "missing definitions");
  for (const name of ["HubCommand", "SubagentViewOperation"]) insist(!Object.hasOwn(schema.$defs, name), `${name} is generated from commands`);
  const table = schema.commands ?? {};
  const commandNames = Object.keys(table);
  insist(commandNames.every((name) => /^[a-z][a-z_]*$/.test(name)), "invalid command name");
  const definitions = commandNames.length ? { ...schema.$defs, HubCommand: { enum: commandNames }, SubagentViewOperation: { enum: commandNames.filter((name) => table[name].subagent === true) } } : schema.$defs;
  for (const name of Object.keys(definitions)) insist(identifier.test(name), "invalid definition name");
  const target = (ref) => {
    insist(typeof ref === "string" && ref.startsWith("#/$defs/"), "only local definition references supported");
    const name = ref.slice(8); insist(Object.hasOwn(definitions, name), "unknown reference"); return name;
  };
  target(schema.$ref);
  const checked = new Set(); const walking = new Set();
  const visit = (node) => {
    insist(!walking.has(node), "recursive references unsupported");
    if (checked.has(node)) return;
    keys(node, ["description", "$ref", "type", "const", "enum", "anyOf", "oneOf", "properties", "required", "additionalProperties", "minLength", "maxLength", "pattern", "format", "minimum", "maximum", "items", "minItems", "maxItems"]);
    if (node.description !== undefined) insist(typeof node.description === "string", "invalid description");
    const shapeKeys = Object.keys(node).filter((key) => key !== "description");
    checked.add(node); walking.add(node);
    if (node.$ref !== undefined) {
      insist(shapeKeys.length === 1, "reference siblings unsupported"); visit(definitions[target(node.$ref)]);
    } else if (node.anyOf !== undefined) {
      // A string union may name string enums or constants by reference.
      const textual = (child) => { const value = child.$ref ? definitions[target(child.$ref)] : child; return value.type === "string" || (value.enum !== undefined && value.enum.every((item) => typeof item === "string")) || typeof value.const === "string"; };
      insist(shapeKeys.length === 1 && Array.isArray(node.anyOf) && ((node.anyOf.length === 2 && node.anyOf[1]?.type === "null") || (node.anyOf.length >= 2 && node.anyOf.length <= 8 && node.anyOf.every(textual))), "only nullable or bounded string anyOf supported");
      for (const child of node.anyOf) visit(child);
      insist(!nullable(node.anyOf[0]), "nested nullable unsupported");
    } else if (node.oneOf !== undefined) {
      insist(shapeKeys.length === 1 && Array.isArray(node.oneOf) && node.oneOf.length >= 2 && node.oneOf.length <= 8, "only bounded discriminated oneOf supported");
      for (const child of node.oneOf) visit(child);
      const branches = node.oneOf.map(resolve);
      insist(branches.every((branch) => branch.type === "object"), "oneOf variants must be objects");
      // Validators accept the first variant that matches, so no value may match two.
      // Two variants exclude each other by a required constant they give
      // different values, or by a property one requires and the other forbids.
      const constant = (branch, key) => branch.required.includes(key) && Object.hasOwn(resolve(branch.properties[key]), "const") ? quote(resolve(branch.properties[key]).const) : undefined;
      const forbids = (branch, key) => !branch.additionalProperties && !Object.hasOwn(branch.properties, key);
      const exclusive = (a, b) => a.required.some((key) => (constant(a, key) !== undefined && constant(b, key) !== undefined && constant(a, key) !== constant(b, key)) || forbids(b, key)) || b.required.some((key) => forbids(a, key));
      insist(branches.every((a, i) => branches.slice(i + 1).every((b) => exclusive(a, b))), "oneOf variants must exclude each other by a required constant or a required property the other forbids");
    } else if (node.enum !== undefined) {
      insist(shapeKeys.length === 1 && Array.isArray(node.enum) && node.enum.length > 0 && new Set(node.enum).size === node.enum.length && node.enum.every((value) => typeof value === "string" && value.length > 0 && value.length <= 128 && value.isWellFormed() && !/[\x00-\x1f\x7f-\x9f]/.test(value)), "only distinct bounded string enums supported");
    } else if (Object.hasOwn(node, "const")) {
      insist(shapeKeys.length === 1 && (typeof node.const === "string" || typeof node.const === "boolean" || Number.isSafeInteger(node.const)), "unsupported constant");
      if (typeof node.const === "string") insist(node.const.isWellFormed(), "invalid Unicode constant");
    } else if (node.type === "object") {
      insist(shapeKeys.every((key) => ["type", "properties", "required", "additionalProperties"].includes(key)), "unsupported object constraint");
      insist(node.properties && Array.isArray(node.required) && typeof node.additionalProperties === "boolean", "explicit object policy required");
      insist(new Set(node.required).size === node.required.length && node.required.every((key) => Object.hasOwn(node.properties, key)), "invalid required list");
      for (const [key, child] of Object.entries(node.properties)) { insist(identifier.test(key), "invalid property name"); visit(child); }
    } else if (node.type === "array") {
      insist(shapeKeys.every((key) => ["type", "items", "minItems", "maxItems"].includes(key)), "unsupported array constraint");
      insist(node.items && typeof node.items === "object" && !Array.isArray(node.items), "homogeneous array items required");
      insist(Number.isSafeInteger(node.maxItems) && node.maxItems >= 0 && node.maxItems <= 4096, "explicit bounded array maximum required");
      insist(node.minItems === undefined || (Number.isSafeInteger(node.minItems) && node.minItems >= 0 && node.minItems <= node.maxItems), "invalid array minimum");
      visit(node.items);
    } else if (node.type === "string") {
      insist(shapeKeys.every((key) => ["type", "minLength", "maxLength", "pattern", "format"].includes(key)), "unsupported string constraint");
      insist(node.format === undefined || node.format === "safe-integer", "unsupported format");
      for (const key of ["minLength", "maxLength"]) if (node[key] !== undefined) insist(Number.isSafeInteger(node[key]) && node[key] >= 0, "invalid string bound");
      insist((node.maxLength ?? Infinity) >= (node.minLength ?? 0), "inverted string bounds");
      if (node.pattern !== undefined) patternTokens(node.pattern);
    } else if (node.type === "integer") {
      insist(shapeKeys.every((key) => ["type", "minimum", "maximum"].includes(key)), "unsupported integer constraint");
      insist(Number.isSafeInteger(node.minimum) && Number.isSafeInteger(node.maximum) && node.minimum <= node.maximum, "explicit safe integer bounds required");
    } else if (node.type === "null" || node.type === "boolean") {
      insist(shapeKeys.length === 1, "unsupported primitive constraint");
    } else insist(shapeKeys.length === 0, "unsupported type/constraint");
    walking.delete(node);
  };
  const resolve = (node) => node.$ref ? resolve(definitions[target(node.$ref)]) : node;
  const nullable = (node) => { const value = resolve(node); return value.type === "null" || value.anyOf?.some(child => resolve(child).type === "null") === true; };
  for (const node of Object.values(definitions)) visit(node);
  for (const [name, row] of Object.entries(table)) {
    keys(row, ["args", "result", ...Object.keys(commandColumns), "attachment", "subagent"]);
    for (const key of ["args", "result"]) { keys(row[key], ["$ref"]); target(row[key].$ref); }
    for (const [key, values] of Object.entries(commandColumns)) insist(key === "scope" && row.scope === undefined || values.includes(row[key]), `command ${name} has invalid ${key}`);
    insist(typeof row.attachment === "boolean" && typeof row.subagent === "boolean", `command ${name} needs boolean attachment and subagent`);
    const args = resolve(row.args);
    insist(args.type === "object", `command ${name} arguments must be an object`);
    // Task and attachment callers reach one chat; the scope field names it.
    insist((row.scope !== undefined) === (row.task !== "never" || row.attachment), `command ${name} needs a scope exactly when a task or attachment may call it`);
    insist(row.scope === undefined || Object.hasOwn(args.properties, row.scope), `command ${name} scope is not an argument`);
  }
  // The table types RequestEnvelope.args per command, so the envelope must leave it open.
  if (commandNames.length) insist(schema.$ref === "#/$defs/RequestEnvelope" && quote(definitions.RequestEnvelope?.properties?.args) === "{}" && definitions.RequestEnvelope.properties.command?.$ref === "#/$defs/HubCommand", "the command table needs RequestEnvelope with a HubCommand command and open args");
  // Definitions validate through their public validX and references call it
  // directly. Every other node is named by a hash of its generated bodies, so
  // identical nodes share one validator and schema edits rename nothing else.
  const definitionNames = new Map(Object.entries(definitions).map(([name, node]) => [node, name]));
  const helpers = new Map(); const helperNames = new Map();
  const fn = (node) => {
    if (definitionNames.has(node)) return `valid${definitionNames.get(node)}`;
    if (node.$ref) return `valid${target(node.$ref)}`;
    if (!helperNames.has(node)) {
      const body = { ts: tsChecks(node), zig: zigBody(node) };
      const name = `v_${createHash("sha256").update(`${body.ts}\n${body.zig}`).digest("hex").slice(0, 8)}`;
      insist(!helpers.has(name) || (helpers.get(name).ts === body.ts && helpers.get(name).zig === body.zig), `validator name collision ${name}`);
      helpers.set(name, body); helperNames.set(node, name);
    }
    return helperNames.get(node);
  };
  const tsType = (node) => {
    if (node.$ref) return target(node.$ref);
    if (node.anyOf) return node.anyOf.map(tsType).join(" | ");
    if (node.enum) return node.enum.map(quote).join(" | ");
    if (node.oneOf) return node.oneOf.map(tsType).join(" | ");
    if (node.type === "array") return `(${tsType(node.items)})[]`;
    if (Object.hasOwn(node, "const")) return quote(node.const);
    if (node.type === "object") return `{ ${[...Object.entries(node.properties).map(([key, child]) => `${key}${node.required.includes(key) ? "" : "?"}: ${tsType(child)}`), ...(node.additionalProperties ? ["[key: string]: unknown"] : [])].join("; ")} }`;
    return node.type === "integer" ? "number" : node.type ?? "unknown";
  };
  const zigType = (node) => {
    if (node.$ref) return target(node.$ref);
    if (node.anyOf) return nullable(node) ? `?${zigType(node.anyOf[0])}` : "[]const u8";
    if (node.type === "array") return `[]const ${zigType(node.items)}`;
    if (node.enum) return node.enum.every(value => /^[a-z][A-Za-z0-9_]*$/.test(value)) ? `enum { ${node.enum.map((value) => `@${zigQuote(value)}`).join(", ")} }` : "[]const u8";
    if (node.oneOf) return `union(enum) {
${node.oneOf.map((child, index) => `    case${index}: ${zigType(child)},`).join("\n")}
    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !@This() {
        return jsonParseFromValue(allocator, try std.json.innerParse(std.json.Value, allocator, source, options), options);
    }
    pub fn jsonParseFromValue(allocator: std.mem.Allocator, value: std.json.Value, options: std.json.ParseOptions) !@This() {
        var decode = options;
        decode.ignore_unknown_fields = true;
${node.oneOf.map((child, index) => `        if (${fn(child)}(value)) return .{ .case${index} = try std.json.innerParseFromValue(@FieldType(@This(), "case${index}"), allocator, value, decode) };`).join("\n")}
        return error.UnexpectedToken;
    }
    pub fn jsonStringify(self: @This(), writer: anytype) !void {
        switch (self) {
${node.oneOf.map((_child, index) => `            .case${index} => |value| try writer.write(value),`).join("\n")}
        }
    }
}`;
    if (Object.hasOwn(node, "const")) return typeof node.const === "string" ? "[]const u8" : typeof node.const === "boolean" ? "bool" : "i64";
    if (node.type === "object") return `struct {\n${Object.entries(node.properties).map(([key, child]) => {
      const type = zigType(child); const optional = !node.required.includes(key);
      return `    @${zigQuote(key)}: ${optional && !nullable(child) ? "?" : ""}${type}${optional ? " = null" : ""},`;
    }).join("\n")}${Object.entries(node.properties).some(([key, child]) => !node.required.includes(key) && !nullable(child)) ? `
    // Omit absent nonnullable fields. Encoding them as null would violate the
    // schema. Nullable optional fields retain their legacy null normalization.
    pub fn jsonStringify(self: @This(), writer: anytype) !void {
        try writer.beginObject();
${Object.entries(node.properties).map(([key, child]) => {
      const field = `self.@${zigQuote(key)}`;
      return !node.required.includes(key) && !nullable(child)
        ? `        if (${field}) |value| {\n            try writer.objectField(${zigQuote(key)});\n            try writer.write(value);\n        }`
        : `        try writer.objectField(${zigQuote(key)});\n        try writer.write(${field});`;
    }).join("\n")}
        try writer.endObject();
    }
` : "\n"}}`;
    return ({ string: "[]const u8", integer: "i64", boolean: "bool", null: "@TypeOf(null)" })[node.type] ?? "std.json.Value";
  };
  const tsChecks = (node) => {
    if (node.$ref) return `valid${target(node.$ref)}(x)`;
    if (node.anyOf || node.oneOf) return (node.anyOf ?? node.oneOf).map((child) => `${fn(child)}(x)`).join(" || ");
    if (node.enum) return node.enum.map((value) => `x === ${quote(value)}`).join(" || ");
    if (Object.hasOwn(node, "const")) return `x === ${quote(node.const)}`;
    if (node.type === "string") return [`string(x, ${node.minLength ?? 0}, ${node.maxLength ?? "Infinity"})`, ...(node.pattern === undefined ? [] : [`(new RegExp(${quote(node.pattern)}).exec(x)?.[0] === x)`]), ...(node.format === undefined ? [] : ["safeInteger(x)"])].join(" && ");
    if (node.type === "array") return `array(x, ${node.minItems ?? 0}, ${node.maxItems}, ${fn(node.items)})`;
    if (node.type === "integer") return `typeof x === "number" && Number.isSafeInteger(x) && x >= ${node.minimum} && x <= ${node.maximum}`;
    if (node.type === "null") return "x === null";
    if (node.type === "boolean") return 'typeof x === "boolean"';
    if (node.type === "object") return ["object(x)", ...Object.entries(node.properties).map(([key, child]) => node.required.includes(key) ? `(Object.hasOwn(x, ${quote(key)}) && ${fn(child)}(x.${key}))` : `(!Object.hasOwn(x, ${quote(key)}) || ${fn(child)}(x.${key}))`), ...(node.additionalProperties ? [] : [Object.keys(node.properties).length ? `Object.keys(x).every((key) => ${quote(Object.keys(node.properties))}.includes(key))` : "Object.keys(x).length === 0"])].join(" && ");
    return "true";
  };
  const zigBody = (node) => {
    if (node.$ref) return `return valid${target(node.$ref)}(x);`;
    if (node.anyOf || node.oneOf) return `return ${(node.anyOf ?? node.oneOf).map((child) => `${fn(child)}(x)`).join(" or ")};`;
    if (node.enum) return `return x == .string and (${node.enum.map((value) => `std.mem.eql(u8, x.string, ${zigQuote(value)})`).join(" or ")});`;
    if (Object.hasOwn(node, "const")) return typeof node.const === "string" ? `return x == .string and std.mem.eql(u8, x.string, ${zigQuote(node.const)});` : typeof node.const === "boolean" ? `return x == .bool and x.bool == ${node.const};` : `return integer(x, ${node.const}, ${node.const});`;
    if (node.type === "string") return `if (x != .string) return false;\n    const length = std.unicode.utf8CountCodepoints(x.string) catch return false;\n    ${node.minLength === undefined && node.maxLength === undefined ? "_ = length;" : `if (${[...(node.minLength === undefined ? [] : [`length < ${node.minLength}`]), ...(node.maxLength === undefined ? [] : [`length > ${node.maxLength}`])].join(" or ")}) return false;`}\n    return ${[...(node.pattern === undefined ? [] : [`pattern(x.string, &.{ ${patternTokens(node.pattern).map((token) => `.{ .chars = ${zigQuote(token.chars)}, .min = ${token.min}, .max = ${token.max} }`).join(", ")} })`]), ...(node.format === undefined ? [] : ["safeInteger(x.string)"])].join(" and ") || "true"};`;
    if (node.type === "array") return `if (x != .array or x.array.items.len < ${node.minItems ?? 0} or x.array.items.len > ${node.maxItems}) return false;\n    for (x.array.items) |value| { if (!${fn(node.items)}(value)) return false; }\n    return true;`;
    if (node.type === "integer") return `return integer(x, ${node.minimum}, ${node.maximum});`;
    if (node.type === "null") return "return x == .null;";
    if (node.type === "boolean") return "return x == .bool;";
    if (node.type === "object") return `if (x != .object) return false;\n    ${Object.entries(node.properties).map(([key, child]) => `if (x.object.get(${quote(key)})) |value| {\n        if (!${fn(child)}(value)) return false;\n    }${node.required.includes(key) ? " else return false;" : ""}`).join("\n    ")}\n    ${node.additionalProperties ? "" : Object.keys(node.properties).length === 0 ? "if (x.object.count() != 0) return false;\n    " : `for (x.object.keys()) |key| {\n        if (!(${Object.keys(node.properties).map((key) => `std.mem.eql(u8, key, ${quote(key)})`).join(" or ")})) return false;\n    }\n    `}return true;`;
    return "_ = x;\n    return true;";
  };
  const ref = (row, key) => target(row[key].$ref);
  const literals = (values) => values.map(quote).join(" | ");
  const tableTs = commandNames.length === 0 ? "" : `export interface CommandArgs {
${commandNames.map((name) => `  ${name}: ${ref(table[name], "args")};`).join("\n")}
}
export interface CommandResult {
${commandNames.map((name) => `  ${name}: ${ref(table[name], "result")};`).join("\n")}
}
export type FailureClass = ${literals(commandColumns.failure)};
export type CommandInfo<K extends HubCommand> = {
  readonly args: (x: unknown) => x is CommandArgs[K];
  readonly result: (x: unknown) => x is CommandResult[K];
  readonly failure: FailureClass;
  readonly hub: ${literals(commandColumns.hub)};
  readonly task: ${literals(commandColumns.task)};
  readonly attachment: boolean;
  readonly subagent: boolean;
  readonly scope?: (args: CommandArgs[K]) => string | undefined;
};
export const commands: { readonly [K in HubCommand]: CommandInfo<K> } = {
${commandNames.map((name) => { const row = table[name]; return `  ${name}: { args: valid${ref(row, "args")}, result: valid${ref(row, "result")}, failure: ${quote(row.failure)}, hub: ${quote(row.hub)}, task: ${quote(row.task)}, attachment: ${row.attachment}, subagent: ${row.subagent}${row.scope === undefined ? "" : `, scope: (args) => args.${row.scope}`} },`; }).join("\n")}
};
export type HubRequest<K extends HubCommand = HubCommand> = { [P in K]: Omit<RequestEnvelope, "command" | "args"> & { command: P; args: CommandArgs[P] } }[K];
export const validHubRequest = (x: unknown): x is HubRequest => validRequestEnvelope(x) && commands[x.command].args(x.args) && (commands[x.command].hub === "optional" || x.hubId !== undefined);
`;
  const switchOn = (body) => `switch (k) {\n${commandNames.map((name) => `        .${name} => ${body(table[name])},`).join("\n")}\n    }`;
  const tableZig = commandNames.length === 0 ? "" : `pub fn CommandArgs(comptime k: HubCommand) type {
    return ${switchOn((row) => ref(row, "args"))};
}
pub fn CommandResult(comptime k: HubCommand) type {
    return ${switchOn((row) => ref(row, "result"))};
}
pub fn validCommandArgs(k: HubCommand, x: std.json.Value) bool {
    return ${switchOn((row) => `valid${ref(row, "args")}(x)`)};
}
pub fn validCommandResult(k: HubCommand, x: std.json.Value) bool {
    return ${switchOn((row) => `valid${ref(row, "result")}(x)`)};
}
pub const HubRequest = union(HubCommand) {
${commandNames.map((name) => `    ${name}: ${ref(table[name], "args")},`).join("\n")}
};
pub const FailureClass = enum { ${commandColumns.failure.join(", ")} };
pub const CommandInfo = struct {
    failure: FailureClass,
    hub: enum { ${commandColumns.hub.join(", ")} },
    task: enum { ${commandColumns.task.join(", ")} },
    attachment: bool,
    subagent: bool,
    scope: ?enum { ${commandColumns.scope.join(", ")} },
};
pub const command_info = std.enums.EnumArray(HubCommand, CommandInfo).init(.{
${commandNames.map((name) => { const row = table[name]; return `    .${name} = .{ .failure = .${row.failure}, .hub = .${row.hub}, .task = .${row.task}, .attachment = ${row.attachment}, .subagent = ${row.subagent}, .scope = ${row.scope === undefined ? "null" : `.${row.scope}`} },`; }).join("\n")}
});
// Validate the args value, then decode it into the command's typed arguments.
pub fn parseCommandArgs(arena: std.mem.Allocator, k: HubCommand, args: std.json.Value) !HubRequest {
    switch (k) {
        inline else => |tag| {
            if (!validCommandArgs(tag, args)) return error.InvalidContract;
            return @unionInit(HubRequest, @tagName(tag), try std.json.parseFromValueLeaky(CommandArgs(tag), arena, args, .{ .ignore_unknown_fields = true }));
        },
    }
}
pub const ParsedRequest = struct { id: []const u8, hubId: ?[]const u8, request: HubRequest };
pub fn parseHubRequest(arena: std.mem.Allocator, x: std.json.Value) !ParsedRequest {
    if (!validRequestEnvelope(x)) return error.InvalidContract;
    const command = std.meta.stringToEnum(HubCommand, x.object.get("command").?.string) orelse return error.InvalidContract;
    const hub_id = x.object.get("hubId");
    if (command_info.get(command).hub == .required and hub_id == null) return error.InvalidContract;
    return .{ .id = x.object.get("id").?.string, .hubId = if (hub_id) |id| id.string else null, .request = try parseCommandArgs(arena, command, x.object.get("args").?) };
}
`;
  const header = "// Generated by scripts/generate-contracts.mjs from contracts/wire.schema.json. DO NOT EDIT.\n";
  const ts = header + `function object(x: unknown): x is Record<string, unknown> { return x !== null && typeof x === "object" && !Array.isArray(x); }\nfunction string(x: unknown, min: number, max: number): x is string {\n  if (typeof x !== "string" || !x.isWellFormed()) return false;\n  if (min === 0 && max === Infinity) return true;\n  let length = 0;\n  for (const _ of x) { if (++length > max) return false; }\n  return length >= min;\n}\nfunction array(x: unknown, min: number, max: number, item: (x: unknown) => boolean): boolean {\n  if (!Array.isArray(x) || x.length < min || x.length > max) return false;\n  for (let i = 0; i < x.length; i++) if (!Object.hasOwn(x, i) || !item(x[i])) return false;\n  return true;\n}\nfunction safeInteger(x: string): boolean { return /^[0-9]+$/.test(x) && Number.isSafeInteger(Number(x)); }\n` + Object.entries(definitions).map(([name, node]) => `export type ${name} = ${tsType(node)};\nexport const valid${name} = (x: unknown): x is ${name} => ${tsChecks(node)};\n`).join("") + [...helpers].sort(([a], [b]) => a < b ? -1 : 1).map(([name, body]) => `function ${name}(x: unknown): boolean { return ${body.ts}; }\n`).join("") + tableTs;
  // Validate the entire tree before typed decode. The decoder must ignore
  // extensions globally: a closed root may contain an extensible nested object.
  // The generated guards, not this decoding option, enforce unknown-field policy.
  const zig = header + `const std = @import("std");\n
fn integer(x: std.json.Value, min: i64, max: i64) bool {
    return switch (x) {
        .integer => |n| n >= min and n <= max,
        .float => |n| std.math.isFinite(n) and @floor(n) == n and n >= @as(f64, @floatFromInt(min)) and n <= @as(f64, @floatFromInt(max)),
        else => false,
    };
}
const Token = struct { chars: []const u8, min: usize, max: usize };
fn pattern(value: []const u8, tokens: []const Token) bool {
    var offset: usize = 0;
    for (tokens) |token| {
        var count: usize = 0;
        while (offset < value.len and count < token.max and std.mem.indexOfScalar(u8, token.chars, value[offset]) != null) : (count += 1) { offset += 1; }
        if (count < token.min) return false;
    }
    return offset == value.len;
}
fn safeInteger(value: []const u8) bool {
    if (value.len == 0) return false;
    var n: u64 = 0;
    for (value) |byte| {
        if (byte < '0' or byte > '9') return false;
        n = n * 10 + (byte - '0');
        if (n > 9007199254740991) return false;
    }
    return true;
}
` + Object.entries(definitions).map(([name, node]) => `pub const ${name} = ${zigType(node)};\npub fn valid${name}(x: std.json.Value) bool {\n    ${zigBody(node)}\n}\npub fn parse${name}(allocator: std.mem.Allocator, encoded: []const u8) !std.json.Parsed(${name}) {\n    const raw = try std.json.parseFromSlice(std.json.Value, allocator, encoded, .{});\n    defer raw.deinit();\n    if (!valid${name}(raw.value)) return error.InvalidContract;\n    return std.json.parseFromSlice(${name}, allocator, encoded, .{ .ignore_unknown_fields = true });\n}\n`).join("") + [...helpers].sort(([a], [b]) => a < b ? -1 : 1).map(([name, body]) => `fn ${name}(x: std.json.Value) bool {\n    ${body.zig}\n}\n`).join("") + tableZig;
  return { ts, zig };
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const root = new URL("../", import.meta.url);
  const schema = JSON.parse(readFileSync(new URL("contracts/wire.schema.json", root), "utf8"));
  const outputs = compileSchema(schema);
  // Zig formatting is part of generation, using the project's pinned compiler.
  const { execFileSync } = await import("node:child_process");
  outputs.zig = execFileSync("zig", ["fmt", "--stdin"], { input: outputs.zig, encoding: "utf8" });
  const paths = { ts: "runtime/src/generated/contracts.ts", zig: "src/generated/contracts.zig" };
  for (const [language, path] of Object.entries(paths)) {
    const url = new URL(path, root);
    if (process.argv.includes("--check")) insist(readFileSync(url, "utf8") === outputs[language], `stale generated file ${path}; run npm run contracts:generate`);
    else writeFileSync(url, outputs[language]);
  }
}
