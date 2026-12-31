// boxednode writes the startup snapshot and code cache into node_main.cc as C arrays.
// For mongosh that is a ~190 MB source file, more than g++ can compile on a small machine.
// Emit the same bytes through the assembler's .incbin instead. Safe to run repeatedly.
const fs = require('fs');
const file = require('path').resolve('node_modules/boxednode/lib/helpers.js');
const marker = '// incbin-blobs';
if (!fs.readFileSync(file, 'utf8').includes(marker)) {
  fs.appendFileSync(file, `
${marker}
exports.createUncompressedBlobDefinition = async function (fnName, source) {
  const fs = require('fs'), path = require('path');
  const dir = path.join(__dirname, '..', 'blobs');
  fs.mkdirSync(dir, { recursive: true });
  const bin = path.join(dir, fnName + '.bin');
  fs.writeFileSync(bin, source.length ? source : new Uint8Array(1));
  const sym = fnName + '_source_';
  const asm = ['.pushsection .rodata', '.balign 16', '.globl ' + sym, '.hidden ' + sym,
    sym + ':', '.incbin "' + bin + '"', '.popsection', ''].join('\\\\n');
  return \`
  extern "C" const uint8_t \${sym}[];
  asm(\${JSON.stringify(asm).replace(/\\\\\\\\n/g, '\\\\n')});

  std::optional<std::string_view> \${fnName}SV() {
    return {{ reinterpret_cast<const char*>(&\${sym}[0]), \${source.length} }};
  }

  std::vector<char> \${fnName}Vector() {
    return std::vector<char>(
      reinterpret_cast<const char*>(&\${sym}[0]),
      reinterpret_cast<const char*>(&\${sym}[0]) + \${source.length});
  }

  \${blobTypedArrayAccessors(fnName, source.length)}\`;
};
`);
  console.log('patched ' + file);
}
