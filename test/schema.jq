# Reduce an MCP tools/list response to names, types, and annotations.
def shape($defs; $seen):
  if has("$ref") then
    (."$ref" | split("/") | last) as $name
    | if ($seen | index($name)) then $name else $defs[$name] | shape($defs; $seen + [$name]) end
  elif .type == "array" then [.items | shape($defs; $seen)]
  elif has("properties") then .properties | map_values(shape($defs; $seen))
  else .type // "object" end;
select(length == 1) | .[0]
| select(.error == null and (.result.tools | type == "array"))
| [.result.tools[] | select(.name as $name | $actions | split(" ") | index($name))
 | {key: .name,
    value: {readOnly: .annotations.readOnlyHint,
            required: (.inputSchema.required // []),
            input: (.inputSchema | shape(."$defs" // {}; [])),
            output: (.outputSchema // {} | shape(."$defs" // {}; []))}}]
| select((map(.key) | sort) == ($actions | split(" ") | sort))
| from_entries
| select(all(.[];
    (.input | type == "object") and
    (.output | type == "object") and
    (.required | type == "array") and
    (.readOnly | type == "boolean")))
