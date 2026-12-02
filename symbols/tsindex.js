// Reads {files:[{path,content}]} on stdin, prints {symbols:[],calls:[]}.
// argv[2] is the absolute path of typescript.js (the repo's own, read-only).
const fs = require('fs');
const ts = require(process.argv[2]);
const input = JSON.parse(fs.readFileSync(0, 'utf8'));
const out = { symbols: [], calls: [] };

function docOf(text, node) {
  const rs = ts.getLeadingCommentRanges(text, node.getFullStart());
  if (!rs || rs.length === 0) return '';
  const r = rs[rs.length - 1];
  return text.slice(r.pos, r.end).replace(/^\s*\/\*+|\*+\/\s*$/g, '').replace(/^\s*\*+ ?/gm, '').replace(/^\s*\/\/+ ?/gm, '').replace(/\s+/g, ' ').trim().slice(0, 200);
}

for (const f of input.files) {
  const ext = f.path.slice(f.path.lastIndexOf('.')).toLowerCase();
  const kind = ext === '.tsx' ? ts.ScriptKind.TSX : ext === '.jsx' ? ts.ScriptKind.JSX : ext === '.js' ? ts.ScriptKind.JS : ts.ScriptKind.TS;
  let sf;
  try {
    sf = ts.createSourceFile(f.path, f.content, ts.ScriptTarget.Latest, true, kind);
  } catch (e) {
    continue;
  }
  const line = (n) => sf.getLineAndCharacterOfPosition(n.getStart(sf)).line + 1;
  const add = (name, k, node, docNode) => {
    if (!name) return;
    out.symbols.push({ name, kind: k, file: f.path, line: line(node), doc: docOf(f.content, docNode || node) });
  };
  for (const st of sf.statements) {
    if (ts.isFunctionDeclaration(st) && st.name) add(st.name.text, 'function', st);
    else if (ts.isClassDeclaration(st) && st.name) {
      add(st.name.text, 'class', st);
      for (const m of st.members) {
        if ((ts.isMethodDeclaration(m) || ts.isPropertyDeclaration(m)) && m.name && ts.isIdentifier(m.name)) {
          add(st.name.text + '.' + m.name.text, 'method', m);
        }
      }
    } else if (ts.isInterfaceDeclaration(st)) add(st.name.text, 'interface', st);
    else if (ts.isTypeAliasDeclaration(st)) add(st.name.text, 'type', st);
    else if (ts.isEnumDeclaration(st)) add(st.name.text, 'enum', st);
    else if (ts.isVariableStatement(st)) {
      const k = (st.declarationList.flags & ts.NodeFlags.Const) ? 'const' : 'var';
      for (const d of st.declarationList.declarations) {
        if (ts.isIdentifier(d.name)) add(d.name.text, k, d, st);
      }
    }
  }
  const walk = (n) => {
    if (ts.isCallExpression(n) || ts.isNewExpression(n)) {
      const e = n.expression;
      let name = '';
      if (ts.isIdentifier(e)) name = e.text;
      else if (ts.isPropertyAccessExpression(e)) name = e.name.text;
      if (name) out.calls.push({ name, file: f.path, line: line(n) });
    }
    ts.forEachChild(n, walk);
  };
  walk(sf);
}
process.stdout.write(JSON.stringify(out));
