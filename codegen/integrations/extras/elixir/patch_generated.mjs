// Post-generation fix for openapi-generator's Elixir client (5.4.0).
//
//   node patch_generated.mjs <client>/lib
//
// A free-form JSON property (no schema, e.g. the error envelope's `details`) is generated as
//   |> deserialize(:"details", :struct, CrosslySellerAPI.Model.AnyType, options)
// but no Model.AnyType module is ever emitted, so decoding any response that carries the property raises
// UndefinedFunctionError. Free-form JSON needs no decoding: drop those pipeline steps and keep the decoded map.
// Idempotent; run by codegen/ci/check-elixir.sh on its copy and by the release build on seller/ and buyer/.
import fs from 'node:fs';
import path from 'node:path';

const root = process.argv[2];
if (!root || !fs.existsSync(root)) {
  console.error('usage: node patch_generated.mjs <client>/lib');
  process.exit(2);
}
const step = /^[ \t]*\|> deserialize\(:"[^"]+", :(?:struct|list|map), [A-Za-z0-9_.]+\.Model\.AnyType, options\)\r?\n/gm;
let files = 0;
let steps = 0;
const walk = (dir) => {
  for (const e of fs.readdirSync(dir, { withFileTypes: true })) {
    const p = path.join(dir, e.name);
    if (e.isDirectory()) walk(p);
    else if (e.name.endsWith('.ex')) {
      const s = fs.readFileSync(p, 'utf8');
      const n = (s.match(step) || []).length;
      if (n) {
        fs.writeFileSync(p, s.replace(step, ''));
        files += 1;
        steps += n;
      }
    }
  }
};
walk(root);
console.log(`patch_generated: dropped ${steps} AnyType deserialize step(s) in ${files} file(s) under ${root}`);
