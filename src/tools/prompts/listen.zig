//! Schema for the `listen` harness tool: register a decision to wait for a
//! long-running task and be notified when it finishes.

const validate = @import("validate.zig");

pub const name = "listen";

pub const description: []const u8 =
    "Wait for a background task or subagent you already started. Give the id(s) returned by bash with run_in_background, check, or task. You are NOT blocked: keep working, and when the task ends zode injects a listening-complete message so you can continue. Use this instead of polling in a loop or sleeping.";

const parameters: []const u8 =
    "{\"type\":\"object\",\"properties\":{\"ids\":{\"type\":\"array\",\"items\":{\"type\":\"integer\"},\"description\":\"task ids to listen to\"},\"id\":{\"type\":\"integer\",\"description\":\"single task id (alternative to ids)\"},\"all\":{\"type\":\"boolean\",\"description\":\"listen to every live background job at once\"},\"kind\":{\"type\":\"string\",\"enum\":[\"background\",\"subagent\"],\"description\":\"what kind of id; defaults to background\"},\"label\":{\"type\":\"string\",\"description\":\"short name shown in the TUI listening strip\"}},\"required\":[]}";

pub const json: []const u8 =
    "{\"type\":\"function\",\"function\":{\"name\":\"" ++ name ++
    "\",\"description\":\"" ++ description ++
    "\",\"parameters\":" ++ parameters ++ "}}";

test "listen: the schema entry is valid" {
    try validate.entry(name, description, json);
}
