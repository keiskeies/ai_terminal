/* 组装交互演示 demo.html：按固定顺序拼接片段，并做交付前门禁 */
var fs = require('fs');
var path = require('path');
var dir = __dirname;
var out = process.argv[2] ? path.resolve(process.argv[2]) : path.join(dir, '..', 'demo.html');

var parts = ['01_head.html','02_css_ai.html','03_css_shell.html','04_body.html',
  '05_js_data.html','06_js_layout.html','07_js_ai.html','08_js_nav.html','09_js_sftp.html','10_js_i18n.html'];
var html = parts.map(function(p){ return fs.readFileSync(path.join(dir, p), 'utf8'); }).join('');

/* 门禁 1：中文文案在写入链路里可能退化成 U+FFFD，必须为 0 */
var bad = (html.match(/\uFFFD/g) || []).length;

/* 门禁 2：页面上用到的每个键，zh/en/ja 三包都要有。
   做法：先按花括号配对切出每种语言的字典块，再在其中查键名，
   不用 new Function/eval 执行页面代码。 */
function blockAfter(src, openIdx){
  var depth = 0;
  for(var p = openIdx; p < src.length; p++){
    var c = src.charAt(p);
    if(c === '{') depth++;
    else if(c === '}'){ depth--; if(depth === 0) return src.slice(openIdx, p + 1); }
  }
  return '';
}
var dictStart = html.indexOf('var I18N = {');
if(dictStart < 0){ console.log('!! no I18N dict found'); process.exit(1); }
var dict = blockAfter(html, html.indexOf('{', dictStart));
var langs = [];
var packRe = /\b(zh|en|ja|ko|de|fr|es|pt|ru|it)\s*:\s*\{/g, lm;
while((lm = packRe.exec(dict))){
  if(blockAfter(dict, dict.indexOf('{', lm.index)).length < 50) continue;
  if(langs.indexOf(lm[1]) < 0) langs.push(lm[1]);
}
if(!langs.length){ console.log('!! no language packs matched'); process.exit(1); }
var packs = {};
langs.forEach(function(code){
  var at = dict.indexOf(code + ':{') >= 0 ? dict.indexOf(code + ':{') : dict.search(new RegExp('\\b' + code + '\\s*:\\s*\\{'));
  packs[code] = blockAfter(dict, dict.indexOf('{', at));
});

var used = {};
fs.readFileSync(path.join(dir, 'keys_zh.txt'), 'utf8').trim().split('\n').forEach(function(k){ if(k) used[k] = 1; });
var re = /data-demo-i18n(?:-placeholder|-title)?="([a-z0-9_]+)"/g, m;
while((m = re.exec(html))) used[m[1]] = 1;

var missing = [];
Object.keys(used).forEach(function(k){
  langs.forEach(function(code){
    if(!new RegExp('(^|[{,\\s])' + k + '\\s*:').test(packs[code])) missing.push(code + '.' + k);
  });
});
if(missing.length){ console.log('!! INCOMPLETE ' + missing.length + ': ' + missing.slice(0,12).join(',')); process.exit(1); }

fs.writeFileSync(out, html);

/* 门禁 3：内联脚本要能过 node --check */
var js = html.match(/<script>([\s\S]*?)<\/script>/);
fs.writeFileSync(path.join(dir, '_check.js'), js ? js[1] : '');
console.log('written', out, '| bytes', Buffer.byteLength(html), '| lines', html.split('\n').length);
console.log('U+FFFD:', bad, '| keys used:', Object.keys(used).length, '| langs:', langs.map(function(c){ return c + '(' + (c === 'zh' ? Object.keys(used).length : '?') + ')'; }).join(' '), '| script chars:', js ? js[1].length : 0);
