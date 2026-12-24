# Reduce an MCP tools/list response to names, types, and annotations.
def shape($defs; $seen):
  if has("$ref") then
    (."$ref" | split("/") | last) as $name
    | if ($seen | index($name)) then $name else $defs[$name] | shape($defs; $seen + [$name]) end
  elif .type == "array" then [.items | shape($defs; $seen)]
  elif has("properties") then .properties | map_values(shape($defs; $seen))
  else .type // "object" end;
[.result.tools[] | select(.name as $name | $actions | split(" ") | index($name))
 | {key: .name,
    value: {readOnly: .annotations.readOnlyHint,
            required: (.inputSchema.required // []),
            input: (.inputSchema | shape(."$defs" // {}; [])),
            output: (.outputSchema // {} | shape(."$defs" // {}; []))}}]
| sort_by(.key) | from_entries
